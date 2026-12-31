//! Shared cross-host Markdown memory layer for Loop (P620 Hub <-> iMac <-> Air <-> CMUX CLI).
//!
//! Layout under `~/.local/share/loop/memory/` (overridable via `LOOP_MEMORY_DIR`):
//! - `global/decisions.md`              — cross-project conventions, infra notes, global preferences
//! - `projects/<project>/decisions.md`  — engineering decisions, root-cause pitfalls, key paths
//! - `projects/<project>/research.md`   — strategy hypotheses, validated findings, disproven directions
//!
//! Design invariants:
//! 1. **Plain Markdown as source of truth**: readable directly by `claude` / `agy` in CMUX fallback.
//! 2. **Conflict-free 3-node star sync (P620 Hub <-> iMac / Air)**: every machine entry carries a
//!    deterministic `<!-- loop-mem:id=<hash> ts=... updated_at=... [deleted=1] -->` marker, enabling
//!    lossless `(updated_at, deleted)` LWW atomic merges under `<memory_root>/.sync.lock`.
//! 3. **Zero AGY quota cost**: post-task distillation uses System 2 (OpenCode Go DeepSeek Flash).

use crate::engine::{
    Result, model,
    supervisor::{
        SupervisorConfig,
        opencode_go::{ChatMessage, OpenCodeGoClient},
    },
    workspace_memory,
};
use chrono::{DateTime, Duration as ChronoDuration, SecondsFormat, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
    sync::atomic::{AtomicU64, Ordering},
};

/// Maximum active entries retained per memory file before older entries roll into `archive/`.
pub const MAX_ACTIVE_ENTRIES_PER_FILE: usize = 64;
/// Maximum characters injected into a fresh task's effective prompt (~1,200–1,500 tokens).
pub const DEFAULT_PROMPT_MEMORY_CHARS: usize = 3200;
/// Independent compact character budget for cross-project Global Iron Rules (~5–10 crisp rules).
pub const DEFAULT_GLOBAL_IRON_RULES_CHARS: usize = 1000;
/// Section header for the compact cross-project Global Iron Rules block.
pub const GLOBAL_IRON_RULES_HEADER: &str = "[Loop Global Iron Rules — cross-project constraints]";
/// Default lookback window in days for `memory-backfill`.
pub const DEFAULT_BACKFILL_DAYS: u32 = 14;
/// Default maximum tasks scanned per `memory-backfill` run.
pub const DEFAULT_BACKFILL_LIMIT: usize = 40;
/// Minimum trimmed `result_text` character count eligible for historical backfill.
pub const MIN_BACKFILL_RESULT_CHARS: usize = 200;
/// Deterministic TTL in days for `episodic` entries (`utility < 4`) before bi-temporal soft-invalidation.
pub const EPISODIC_TTL_DAYS: i64 = 7;
/// Soft-decay threshold in days for `research` bucket entries during L2 consolidation and V2 TTL self-heal.
/// Active `research` entries (excluding `[FALSIFIED]` dead-end markers) whose `effective_updated_at`
/// is strictly older than this threshold are annotated with `stale_research=true (>14d)`.
pub const STALE_RESEARCH_DAYS: i64 = 14;
/// Maximum characters of `FACTS.md` included in `[Project Reality Anchor]` during L2 consolidation.
const MAX_CONSOLIDATE_REALITY_FACTS_CHARS: usize = crate::engine::repo_steward::MAX_FACTS_CHARS;
/// Maximum recent commits included from `git log -n 20 --oneline` in `[Project Reality Anchor]`.
const MAX_CONSOLIDATE_REALITY_GIT_COMMITS: usize = 20;

/// Maximum characters for a compact 1-line L1 index summary per memory entry.
pub const MAX_ENTRY_SUMMARY_CHARS: usize = 48;
/// Unexpanded index exposure threshold after which an ignored entry receives a ranking penalty.
pub const UNEXPANDED_EXPOSURE_DECAY_THRESHOLD: u32 = 8;

static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn is_zero_i32_mem(v: &i32) -> bool {
    *v == 0
}

fn is_zero_u32_mem(v: &u32) -> bool {
    *v == 0
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MemoryEntry {
    pub id: String,
    pub timestamp: String,
    #[serde(default)]
    pub updated_at: String,
    pub host: String,
    pub project: String,
    pub bucket: String,
    #[serde(default)]
    pub task_ref: Option<String>,
    pub text: String,
    #[serde(default)]
    pub deleted: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub paths: Vec<String>,
    #[serde(default, skip_serializing_if = "is_zero_i32_mem")]
    pub utility: i32,
    #[serde(default, skip_serializing_if = "is_zero_u32_mem")]
    pub exposures: u32,
    #[serde(default, skip_serializing_if = "is_zero_u32_mem")]
    pub expansions: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invalidated_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub superseded_by: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tier: Option<String>,
}

/// Normalize an optional memory lifecycle tier (`"durable"` or `"episodic"`).
/// `[FALSIFIED]` dead-end guardrails always normalize to `None` (`"durable"`),
/// and `"durable"` is stored canonically as `None` so Markdown headers remain
/// clean and backwards-compatible with legacy files.
pub fn normalize_entry_tier(raw: Option<&str>, text: &str) -> Option<String> {
    if text.to_ascii_uppercase().contains("[FALSIFIED]") {
        return None;
    }
    match raw.map(str::trim) {
        Some(t) if t.eq_ignore_ascii_case("episodic") => Some("episodic".to_owned()),
        _ => None,
    }
}

impl MemoryEntry {
    pub fn effective_updated_at(&self) -> &str {
        if self.updated_at.trim().is_empty() {
            &self.timestamp
        } else {
            &self.updated_at
        }
    }

    pub fn is_invalidated(&self) -> bool {
        self.invalidated_at
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
            || self
                .superseded_by
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
    }

    pub fn is_active(&self) -> bool {
        !self.deleted && !self.is_invalidated()
    }

    pub fn is_falsified(&self) -> bool {
        self.text.to_ascii_uppercase().contains("[FALSIFIED]")
    }

    pub fn is_episodic(&self) -> bool {
        !self.is_falsified()
            && self
                .tier
                .as_deref()
                .is_some_and(|t| t.trim().eq_ignore_ascii_case("episodic"))
    }

    pub fn effective_tier(&self) -> &'static str {
        if self.is_episodic() {
            "episodic"
        } else {
            "durable"
        }
    }

    /// Return the explicit `summary` when set, otherwise derive a crisp <= 48-char 1-line title.
    pub fn effective_summary(&self) -> String {
        if let Some(ref s) = self.summary
            && !s.trim().is_empty()
        {
            return s.trim().to_owned();
        }
        let clean = self.text.trim();
        if clean.chars().count() <= MAX_ENTRY_SUMMARY_CHARS {
            return clean.to_owned();
        }
        for sep in ['。', '；', ';'] {
            if let Some((first, _)) = clean.split_once(sep) {
                let count = first.trim().chars().count();
                if (8..=MAX_ENTRY_SUMMARY_CHARS).contains(&count) {
                    return first.trim().to_owned();
                }
            }
        }
        let clipped: String = clean
            .chars()
            .take(MAX_ENTRY_SUMMARY_CHARS.saturating_sub(1))
            .collect();
        format!("{}…", clipped.trim_end())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SyncReport {
    pub peer: String,
    pub files_merged: usize,
    pub entries_total: usize,
    pub pushed_to_peer: bool,
}

/// Root directory for Loop's shared Markdown memory on this machine.
/// Resolve the memory directory colocated with a specific `engine.sqlite3` path
/// (respecting `LOOP_MEMORY_DIR` when explicitly set). Keeps production at
/// `~/.local/share/loop/memory` while isolating `TempDir` test stores from host memory.
pub fn memory_root_for_db(db_path: &Path) -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_MEMORY_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        return parent.join("memory");
    }
    memory_root()
}

pub fn memory_root() -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_MEMORY_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join("loop/memory");
    }
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop/memory"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-memory"))
}

/// Default SQLite database path for `loop-engine` on this host (`LOOP_ENGINE_DB` overrideable).
pub fn default_engine_db_path() -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_ENGINE_DB").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join("loop/engine.sqlite3");
    }
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop/engine.sqlite3"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-engine.sqlite3"))
}

/// Normalize a raw node name or hostname into a canonical Loop host label (`air`, `imac`, `p620`,
/// or a sanitized lowercase short hostname).
pub fn normalize_host_label(raw: &str) -> Option<String> {
    let short = raw
        .trim()
        .to_ascii_lowercase()
        .split('.')
        .next()
        .unwrap_or("")
        .trim()
        .to_owned();
    if short.is_empty() || matches!(short.as_str(), "localhost" | "localhost6") {
        return None;
    }
    if short.contains("p620") || short.contains("thinkstation") {
        return Some("p620".to_owned());
    }
    if short.contains("imac") {
        return Some("imac".to_owned());
    }
    if short.contains("macbook")
        || short
            .split(|c: char| !c.is_ascii_alphanumeric())
            .any(|tok| matches!(tok, "air" | "mba"))
    {
        return Some("air".to_owned());
    }
    let cleaned: String = short
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    let trimmed = cleaned.trim_matches(|c| c == '-' || c == '_');
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

/// Pure helper resolving node identity from `LOOP_NODE_NAME` first, then local hostname,
/// and finally OS default (`imac` on macOS, `p620` on Linux).
pub fn resolve_host_label(env_node_name: Option<&str>, hostname: Option<&str>) -> String {
    if let Some(label) = env_node_name.and_then(normalize_host_label) {
        return label;
    }
    if let Some(label) = hostname.and_then(normalize_host_label) {
        return label;
    }
    if cfg!(target_os = "macos") {
        "imac".to_owned()
    } else {
        "p620".to_owned()
    }
}

/// Detect canonical Loop host label (`air` / `imac` / `p620`), preferring `LOOP_NODE_NAME`
/// over the local system hostname.
pub fn detect_host_label() -> String {
    let env_node = std::env::var("LOOP_NODE_NAME").ok();
    let sys_host = local_system_hostname();
    resolve_host_label(env_node.as_deref(), sys_host.as_deref())
}

fn local_system_hostname() -> Option<String> {
    let uname_host = rustix::system::uname()
        .nodename()
        .to_string_lossy()
        .trim()
        .to_owned();
    if !uname_host.is_empty() {
        return Some(uname_host);
    }
    if let Ok(text) = fs::read_to_string("/proc/sys/kernel/hostname") {
        let trimmed = text.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_owned());
        }
    }
    for bin in [
        "/bin/hostname",
        "/usr/bin/hostname",
        "/opt/homebrew/bin/hostname",
    ] {
        let p = Path::new(bin);
        if p.is_file()
            && let Ok(out) = Command::new(p).output()
            && out.status.success()
        {
            let name = String::from_utf8_lossy(&out.stdout).trim().to_owned();
            if !name.is_empty() {
                return Some(name);
            }
        }
    }
    None
}

pub fn sanitize_project(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim_matches(|c| c == '.' || c == '_');
    if trimmed.is_empty() {
        "global".to_owned()
    } else {
        trimmed.chars().take(64).collect()
    }
}

pub fn resolve_bucket(raw: &str) -> Result<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "decisions" | "decision" | "engineering" | "eng" => Ok("decisions"),
        "research" | "strategy" | "quant" => Ok("research"),
        _ => Err("MEMORY_BUCKET_INVALID".into()),
    }
}

pub fn memory_file_path(root: &Path, project: Option<&str>, bucket: &str) -> PathBuf {
    let bucket_file = format!("{bucket}.md");
    match project
        .map(str::trim)
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
    {
        Some(proj) => root
            .join("projects")
            .join(sanitize_project(proj))
            .join(bucket_file),
        None => root.join("global").join(bucket_file),
    }
}

/// Acquire an exclusive advisory `flock` on `<memory_root>/.sync.lock`.
fn acquire_sync_lock(root: &Path) -> Result<fs::File> {
    fs::create_dir_all(root).map_err(|e| format!("MEMORY_DIR_CREATE:{e}"))?;
    let lock_path = root.join(".sync.lock");
    let file = fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|e| format!("MEMORY_LOCK_OPEN:{e}"))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::LockExclusive)
        .map_err(|e| format!("MEMORY_LOCK_FLOCK:{e}"))?;
    Ok(file)
}

/// Advance a timestamp strictly beyond `prev_iso` (monotonic millisecond step) so rapid
/// causal edits / deletes / restores never tie or lose to an earlier state.
fn advance_timestamp_after(prev_iso: &str) -> String {
    let now_dt = DateTime::<Utc>::from(std::time::SystemTime::now());
    if let Ok(prev_dt) = DateTime::parse_from_rfc3339(prev_iso) {
        let prev_utc = prev_dt.with_timezone(&Utc);
        let min_next = prev_utc + ChronoDuration::milliseconds(1);
        let chosen = if now_dt >= min_next { now_dt } else { min_next };
        return chosen.to_rfc3339_opts(SecondsFormat::Millis, true);
    }
    let now_str = model::now();
    if now_str.as_str() > prev_iso {
        now_str
    } else {
        format!("{prev_iso}Z")
    }
}

pub(crate) fn compare_timestamps(a: &str, b: &str) -> std::cmp::Ordering {
    match (
        DateTime::parse_from_rfc3339(a),
        DateTime::parse_from_rfc3339(b),
    ) {
        (Ok(da), Ok(db)) => da.cmp(&db),
        _ => a.cmp(b),
    }
}

fn normalize_nonempty_opt(opt: &Option<String>) -> Option<&str> {
    opt.as_deref().map(str::trim).filter(|s| !s.is_empty())
}

fn compare_opt_timestamps(a: Option<&str>, b: Option<&str>) -> std::cmp::Ordering {
    match (a, b) {
        (None, None) => std::cmp::Ordering::Equal,
        (Some(_), None) => std::cmp::Ordering::Greater,
        (None, Some(_)) => std::cmp::Ordering::Less,
        (Some(ia), Some(ib)) => compare_timestamps(ia, ib).then_with(|| ia.cmp(ib)),
    }
}

/// Deterministic `(updated_at, deleted)` LWW ordering for merging two versions of the same entry ID.
/// - Higher `updated_at` wins.
/// - On exact `updated_at` tie, `deleted = true` wins over `deleted = false` and `is_invalidated()`
///   wins over active entries so tombstones and soft-invalidations never resurrect.
/// - Remaining ties break across the complete normalized field chain (`invalidated_at`,
///   `superseded_by`, normalized `tier`, `utility`, `expansions`, `exposures`, `text`, `summary`,
///   `paths`, `host`, `task_ref`, `timestamp`, raw `updated_at`) so bidirectional merges are
///   strictly commutative across all 3 nodes.
fn compare_entry_lww(a: &MemoryEntry, b: &MemoryEntry) -> std::cmp::Ordering {
    compare_timestamps(a.effective_updated_at(), b.effective_updated_at())
        .then_with(|| a.deleted.cmp(&b.deleted))
        .then_with(|| a.is_invalidated().cmp(&b.is_invalidated()))
        .then_with(|| {
            compare_opt_timestamps(
                normalize_nonempty_opt(&a.invalidated_at),
                normalize_nonempty_opt(&b.invalidated_at),
            )
        })
        .then_with(|| {
            normalize_nonempty_opt(&a.superseded_by).cmp(&normalize_nonempty_opt(&b.superseded_by))
        })
        .then_with(|| (!a.is_episodic()).cmp(&(!b.is_episodic())))
        .then_with(|| a.utility.cmp(&b.utility))
        .then_with(|| a.expansions.cmp(&b.expansions))
        .then_with(|| a.exposures.cmp(&b.exposures))
        .then_with(|| a.text.cmp(&b.text))
        .then_with(|| normalize_nonempty_opt(&a.summary).cmp(&normalize_nonempty_opt(&b.summary)))
        .then_with(|| a.paths.cmp(&b.paths))
        .then_with(|| a.host.cmp(&b.host))
        .then_with(|| normalize_nonempty_opt(&a.task_ref).cmp(&normalize_nonempty_opt(&b.task_ref)))
        .then_with(|| {
            compare_timestamps(&a.timestamp, &b.timestamp)
                .then_with(|| a.timestamp.cmp(&b.timestamp))
        })
        .then_with(|| a.effective_updated_at().cmp(b.effective_updated_at()))
        .then_with(|| a.id.cmp(&b.id))
}

/// Append a deduplicated entry to a shared Markdown memory file and roll overflow to `archive/`.
pub fn append_entry(
    root: &Path,
    project: Option<&str>,
    bucket: &str,
    host: &str,
    task_ref: Option<&str>,
    text: &str,
) -> Result<MemoryEntry> {
    append_entry_with_meta(
        root,
        project,
        bucket,
        host,
        task_ref,
        text,
        None,
        Vec::new(),
    )
}

/// Append a deduplicated entry with optional V2 `summary` and `paths` globs.
#[allow(clippy::too_many_arguments)]
pub fn append_entry_with_meta(
    root: &Path,
    project: Option<&str>,
    bucket: &str,
    host: &str,
    task_ref: Option<&str>,
    text: &str,
    summary: Option<&str>,
    paths: Vec<String>,
) -> Result<MemoryEntry> {
    append_entry_with_tier(
        root, project, bucket, host, task_ref, text, summary, paths, None,
    )
}

/// Append a deduplicated entry with optional V2 `summary`, `paths` globs, and lifecycle `tier`.
#[allow(clippy::too_many_arguments)]
pub fn append_entry_with_tier(
    root: &Path,
    project: Option<&str>,
    bucket: &str,
    host: &str,
    task_ref: Option<&str>,
    text: &str,
    summary: Option<&str>,
    paths: Vec<String>,
    tier: Option<&str>,
) -> Result<MemoryEntry> {
    let bucket = resolve_bucket(bucket)?;
    let clean_text = normalize_entry_text(text);
    if clean_text.is_empty() {
        return Err("MEMORY_TEXT_REQUIRED".into());
    }
    let clean_summary = summary.and_then(normalize_entry_summary);
    let clean_paths = crate::engine::capsules::normalize_path_globs(paths);
    let scope_project = project
        .map(str::trim)
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
        .map(sanitize_project)
        .unwrap_or_else(|| "global".to_owned());
    let clean_host = host.trim();
    let host_label = if clean_host.is_empty() {
        detect_host_label()
    } else {
        normalize_host_label(clean_host).unwrap_or_else(|| clean_host.to_owned())
    };
    let digest = model::sha(
        format!(
            "{}:{}:{}",
            scope_project,
            bucket,
            clean_text.to_ascii_lowercase()
        )
        .as_bytes(),
    );
    let entry_id = digest[..12].to_owned();

    let _lock = acquire_sync_lock(root)?;
    let path = memory_file_path(root, Some(&scope_project), bucket);
    let existing_raw = fs::read_to_string(&path).unwrap_or_default();
    let (preamble, mut entries) = parse_markdown_document(&existing_raw, &scope_project, bucket);

    let now_ts = model::now();
    let entry = if let Some(pos) = entries.iter().position(|e| e.id == entry_id) {
        let prev = &entries[pos];
        let updated_at = advance_timestamp_after(prev.effective_updated_at());
        let resolved_tier = if tier.is_some() {
            normalize_entry_tier(tier, &clean_text)
        } else {
            normalize_entry_tier(prev.tier.as_deref(), &clean_text)
        };
        let updated = MemoryEntry {
            id: entry_id,
            timestamp: prev.timestamp.clone(),
            updated_at,
            host: host_label,
            project: scope_project.clone(),
            bucket: bucket.to_owned(),
            task_ref: task_ref
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .or_else(|| prev.task_ref.clone()),
            text: clean_text,
            deleted: false,
            summary: clean_summary.or_else(|| prev.summary.clone()),
            paths: if clean_paths.is_empty() {
                prev.paths.clone()
            } else {
                clean_paths
            },
            utility: prev.utility,
            exposures: prev.exposures,
            expansions: prev.expansions,
            invalidated_at: None,
            superseded_by: None,
            tier: resolved_tier,
        };
        entries[pos] = updated.clone();
        updated
    } else {
        let resolved_tier = normalize_entry_tier(tier, &clean_text);
        let fresh = MemoryEntry {
            id: entry_id,
            timestamp: now_ts.clone(),
            updated_at: now_ts,
            host: host_label,
            project: scope_project.clone(),
            bucket: bucket.to_owned(),
            task_ref: task_ref
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
            text: clean_text,
            deleted: false,
            summary: clean_summary,
            paths: clean_paths,
            utility: 0,
            exposures: 0,
            expansions: 0,
            invalidated_at: None,
            superseded_by: None,
            tier: resolved_tier,
        };
        entries.push(fresh.clone());
        fresh
    };

    entries.sort_by(|a, b| a.timestamp.cmp(&b.timestamp).then_with(|| a.id.cmp(&b.id)));

    let active_len = entries.iter().filter(|e| !e.deleted).count();
    if active_len > MAX_ACTIVE_ENTRIES_PER_FILE {
        let to_remove = active_len - MAX_ACTIVE_ENTRIES_PER_FILE;
        let mut candidate_indices: Vec<usize> = entries
            .iter()
            .enumerate()
            .filter(|(_, item)| !item.deleted && item.id != entry.id)
            .map(|(idx, _)| idx)
            .collect();
        candidate_indices.sort_by(|&ia, &ib| {
            let a = &entries[ia];
            let b = &entries[ib];
            let eviction_bucket = |e: &MemoryEntry| -> u8 {
                if e.is_invalidated() {
                    0
                } else if e.is_falsified() {
                    6
                } else if e.utility <= 0 && e.is_episodic() {
                    1
                } else if e.utility <= 0 {
                    2
                } else if e.utility < 4 && e.is_episodic() {
                    3
                } else if e.utility < 4 {
                    4
                } else {
                    5
                }
            };
            eviction_bucket(a)
                .cmp(&eviction_bucket(b))
                .then_with(|| {
                    compare_timestamps(a.effective_updated_at(), b.effective_updated_at())
                })
                .then_with(|| a.timestamp.cmp(&b.timestamp))
                .then_with(|| a.utility.cmp(&b.utility))
                .then_with(|| (!a.is_episodic()).cmp(&(!b.is_episodic())))
                .then_with(|| a.id.cmp(&b.id))
        });
        let evict_set: BTreeSet<usize> = candidate_indices.into_iter().take(to_remove).collect();
        let mut archived = Vec::with_capacity(evict_set.len());
        let mut retained = Vec::with_capacity(entries.len().saturating_sub(evict_set.len()));
        for (idx, item) in entries.into_iter().enumerate() {
            if evict_set.contains(&idx) {
                archived.push(item);
            } else {
                retained.push(item);
            }
        }
        entries = retained;

        let archive_path = path
            .parent()
            .unwrap_or(root)
            .join("archive")
            .join(format!("{bucket}.md"));
        let prev_archive = fs::read_to_string(&archive_path).unwrap_or_default();
        let (arch_preamble, mut arch_entries) =
            parse_markdown_document(&prev_archive, &scope_project, bucket);
        for item in archived {
            if let Some(pos) = arch_entries.iter().position(|e| e.id == item.id) {
                if compare_entry_lww(&item, &arch_entries[pos]).is_gt() {
                    arch_entries[pos] = item;
                }
            } else {
                arch_entries.push(item);
            }
        }
        arch_entries.sort_by(|a, b| a.timestamp.cmp(&b.timestamp).then_with(|| a.id.cmp(&b.id)));
        let arch_header = if arch_preamble.trim().is_empty() {
            default_header(&scope_project, bucket, true)
        } else {
            arch_preamble
        };
        write_atomic(
            &archive_path,
            &format_markdown_document(&arch_header, &arch_entries),
        )?;
    }

    let header = if preamble.trim().is_empty() {
        default_header(&scope_project, bucket, false)
    } else {
        preamble
    };
    write_atomic(&path, &format_markdown_document(&header, &entries))?;
    Ok(entry)
}

/// Edit an existing entry's text in-place (preserving `id` and advancing `updated_at` for LWW).
pub fn update_entry(root: &Path, id: &str, text: &str, host: Option<&str>) -> Result<MemoryEntry> {
    let target_id = id.trim();
    if target_id.is_empty() {
        return Err("MEMORY_ID_REQUIRED".into());
    }
    let clean_text = normalize_entry_text(text);
    if clean_text.is_empty() {
        return Err("MEMORY_TEXT_REQUIRED".into());
    }
    let host_override = host
        .map(str::trim)
        .filter(|h| !h.is_empty())
        .map(|h| normalize_host_label(h).unwrap_or_else(|| h.to_owned()));

    mutate_entry_by_id(root, target_id, |entry| {
        entry.text = clean_text.clone();
        if entry.is_falsified() {
            entry.tier = None;
        }
        entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
        if let Some(ref h) = host_override {
            entry.host = h.clone();
        }
    })
}

/// Edit an existing entry's `text`, `summary`, `paths`, and/or `tier` in-place while preserving
/// its `id`, utility counters, and advancing `updated_at` for LWW convergence.
pub fn update_entry_with_meta(
    root: &Path,
    id: &str,
    text: Option<&str>,
    summary: Option<&str>,
    paths: Option<Vec<String>>,
    tier: Option<&str>,
    host: Option<&str>,
) -> Result<MemoryEntry> {
    let target_id = id.trim().strip_prefix("m:").unwrap_or(id.trim());
    if target_id.is_empty() {
        return Err("MEMORY_ID_REQUIRED".into());
    }
    let clean_text_opt = match text {
        Some(raw) => {
            let cleaned = normalize_entry_text(raw);
            if cleaned.is_empty() {
                return Err("MEMORY_TEXT_REQUIRED".into());
            }
            Some(cleaned)
        }
        None => None,
    };
    let clean_paths_opt = paths.map(crate::engine::capsules::normalize_path_globs);
    let host_override = host
        .map(str::trim)
        .filter(|h| !h.is_empty())
        .map(|h| normalize_host_label(h).unwrap_or_else(|| h.to_owned()));

    mutate_entry_by_id(root, target_id, |entry| {
        if let Some(ref new_text) = clean_text_opt {
            let text_changed = entry.text != *new_text;
            entry.text = new_text.clone();
            if text_changed && summary.is_none() {
                entry.summary = None;
                if entry.text.chars().count() > MAX_ENTRY_SUMMARY_CHARS {
                    entry.summary = Some(entry.effective_summary());
                }
            }
        }
        if let Some(raw_summary) = summary {
            entry.summary = normalize_entry_summary(raw_summary);
        }
        if let Some(ref new_paths) = clean_paths_opt {
            entry.paths = new_paths.clone();
        }
        if entry.is_falsified() {
            entry.tier = None;
        } else if let Some(raw_tier) = tier {
            entry.tier = normalize_entry_tier(Some(raw_tier), &entry.text);
        }
        if let Some(ref h) = host_override {
            entry.host = h.clone();
        }
        entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
    })
}

/// Tombstone-delete an entry by `id` (`deleted=1`, monotonic `updated_at`) so peers never resurrect it.
pub fn delete_entry(root: &Path, id: &str) -> Result<MemoryEntry> {
    let target_id = id.trim();
    if target_id.is_empty() {
        return Err("MEMORY_ID_REQUIRED".into());
    }
    mutate_entry_by_id(root, target_id, |entry| {
        entry.deleted = true;
        entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
    })
}

/// Restore a tombstone-deleted or bi-temporally soft-invalidated entry by `id`
/// (`deleted=0`, clears `invalidated_at`/`superseded_by`, resets decay counters, monotonic `updated_at`).
pub fn restore_entry(root: &Path, id: &str) -> Result<MemoryEntry> {
    let target_id = id.trim().strip_prefix("m:").unwrap_or(id.trim());
    if target_id.is_empty() {
        return Err("MEMORY_ID_REQUIRED".into());
    }
    mutate_entry_by_id(root, target_id, |entry| {
        entry.deleted = false;
        entry.invalidated_at = None;
        entry.superseded_by = None;
        entry.exposures = 0;
        if entry.utility < 0 {
            entry.utility = 0;
        }
        entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
    })
}

/// Bi-temporally soft-invalidate a single active entry by `id` (`invalidated_at` + `superseded_by`),
/// removing it from active prompt indices while keeping it auditable and restorable on disk.
pub fn soft_invalidate_entry(
    root: &Path,
    id: &str,
    superseded_by: Option<&str>,
) -> Result<MemoryEntry> {
    let target_id = id.trim().strip_prefix("m:").unwrap_or(id.trim());
    if target_id.is_empty() {
        return Err("MEMORY_ID_REQUIRED".into());
    }
    let reason = superseded_by
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("manual")
        .chars()
        .filter(|c| !c.is_whitespace() && !c.is_control())
        .take(48)
        .collect::<String>();
    let final_reason = if reason.is_empty() {
        "manual".to_owned()
    } else {
        reason
    };
    let now = model::now();
    mutate_entry_by_id(root, target_id, |entry| {
        if entry
            .invalidated_at
            .as_deref()
            .is_none_or(|s| s.trim().is_empty())
        {
            entry.invalidated_at = Some(now.clone());
        }
        entry.superseded_by = Some(final_reason.clone());
        entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
    })
}

/// Summary metrics emitted by V2 deterministic memory self-healing (`self_heal_v2_entries`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SelfHealReport {
    pub scanned_entries: usize,
    pub summaries_backfilled: usize,
    pub paths_inferred: usize,
    pub decayed_invalidated: usize,
}

/// Conservatively extract up to 4 repo-relative path globs explicitly mentioned in `text`.
pub fn infer_path_globs_from_text(text: &str) -> Vec<String> {
    const KNOWN_ROOTS: &[&str] = &[
        "kernel/",
        "MonitorApp/",
        "scripts/",
        "architecture/",
        "docs/",
        "native/",
        "loop/",
        "crates/",
        "src/",
        "tests/",
        "apps/",
        "configs/",
        ".cargo/",
        ".github/",
    ];
    const KNOWN_EXTS: &[&str] = &[
        ".rs", ".swift", ".toml", ".json", ".md", ".sh", ".yml", ".yaml", ".sql", ".ts", ".js",
    ];
    let mut raw_globs = Vec::new();
    for raw_tok in text.split(|c: char| {
        c.is_whitespace()
            || matches!(
                c,
                '`' | '"'
                    | '\''
                    | '('
                    | ')'
                    | '['
                    | ']'
                    | '{'
                    | '}'
                    | '<'
                    | '>'
                    | ','
                    | ';'
                    | '，'
                    | '；'
                    | '。'
                    | '：'
            )
    }) {
        let mut tok = raw_tok.trim_matches(|c: char| matches!(c, '.' | ':' | '/'));
        if let Some((base, line_part)) = tok.split_once(':')
            && line_part
                .chars()
                .all(|c| c.is_ascii_digit() || c == '-' || c == 'L')
        {
            tok = base;
        }
        if !tok.contains('/')
            || tok.contains("://")
            || raw_tok.starts_with('/')
            || raw_tok.starts_with('~')
            || tok.contains("..")
            || tok.len() < 4
            || tok.len() > 120
        {
            continue;
        }
        if !tok
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '_' | '-' | '.' | '*' | '?'))
        {
            continue;
        }
        let segs: Vec<&str> = tok.split('/').filter(|s| !s.is_empty()).collect();
        if segs.len() < 2 {
            continue;
        }
        if segs.iter().all(|s| s.chars().all(|c| c.is_ascii_digit())) {
            continue;
        }
        if segs.len() == 2 && matches!(segs[1], "decisions" | "research") {
            continue;
        }
        let has_known_root = KNOWN_ROOTS.iter().any(|r| tok.starts_with(r));
        let has_known_ext = KNOWN_EXTS.iter().any(|ext| tok.ends_with(ext));
        let has_glob = tok.ends_with("/**") || tok.ends_with("/*");
        if !(has_known_root || has_known_ext || has_glob) {
            continue;
        }
        let candidate = if raw_tok.ends_with('/') && !has_known_ext && !has_glob {
            format!("{tok}/**")
        } else if has_known_root
            && !has_known_ext
            && !has_glob
            && segs.last().is_some_and(|s| !s.contains('.'))
        {
            format!("{tok}/**")
        } else {
            tok.to_owned()
        };
        raw_globs.push(candidate);
        if raw_globs.len() >= 6 {
            break;
        }
    }
    let mut normalized = crate::engine::capsules::normalize_path_globs(raw_globs);
    normalized.truncate(4);
    normalized
}

/// Chronic unexpanded exposure threshold for automatic V2 hygiene soft-invalidation.
pub const HYGIENE_DECAY_EXPOSURES_THRESHOLD: u32 = 12;
/// Negative utility floor at or below which non-`[FALSIFIED]` entries are soft-invalidated.
pub const HYGIENE_NEGATIVE_UTILITY_FLOOR: i32 = -3;

fn entry_age_exceeds_days(entry: &MemoryEntry, now: DateTime<Utc>, days: i64) -> bool {
    let Ok(updated) = DateTime::parse_from_rfc3339(entry.effective_updated_at()) else {
        return false;
    };
    now.signed_duration_since(updated.with_timezone(&Utc)) > ChronoDuration::days(days)
}

/// Deterministic zero-LLM V2 self-healing pass under a single `.sync.lock`:
/// 1. Backfills missing `summary` on active entries (`> 48` chars).
/// 2. Infers conservative repo-relative `paths` globs on active entries lacking `paths`.
/// 3. Soft-invalidates TTL-expired (`episodic` `>7d` with `utility < 4`, or `research` `>14d`
///    with `expansions == 0 && utility <= 0`), chronically ignored (`exposures >= 12`,
///    `expansions == 0`, `utility <= 0`), or negative-utility (`utility <= -3`) non-`[FALSIFIED]`
///    entries with auditable lineage.
pub fn self_heal_v2_entries(root: &Path, projects: &[String]) -> Result<SelfHealReport> {
    self_heal_v2_entries_at(
        root,
        projects,
        DateTime::<Utc>::from(std::time::SystemTime::now()),
    )
}

pub(crate) fn self_heal_v2_entries_at(
    root: &Path,
    projects: &[String],
    now_dt: DateTime<Utc>,
) -> Result<SelfHealReport> {
    if !root.exists() {
        return Ok(SelfHealReport::default());
    }
    let scope_filter: BTreeSet<String> = projects
        .iter()
        .map(|p| p.trim())
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
        .map(sanitize_project)
        .collect();
    if !projects.is_empty() && scope_filter.is_empty() {
        return Ok(SelfHealReport::default());
    }

    let _lock = acquire_sync_lock(root)?;
    let local_map = collect_local_markdown(root);
    let now = now_dt.to_rfc3339_opts(SecondsFormat::Millis, true);
    let mut report = SelfHealReport::default();

    for (rel, raw) in &local_map {
        if is_archive_rel_path(rel) {
            continue;
        }
        let (project, bucket) = infer_project_bucket_from_rel(rel);
        if project == "global" {
            continue;
        }
        if !scope_filter.is_empty() && !scope_filter.contains(&project) {
            continue;
        }
        let (preamble, mut entries) = parse_markdown_document(raw, &project, &bucket);
        let mut file_touched = false;

        for entry in &mut entries {
            if !entry.is_active() {
                continue;
            }
            report.scanned_entries += 1;

            if !entry.is_falsified() {
                let is_episodic_ttl = entry.is_episodic()
                    && entry.utility < 4
                    && entry_age_exceeds_days(entry, now_dt, EPISODIC_TTL_DAYS);
                let is_research_ttl = entry.bucket == "research"
                    && entry.expansions == 0
                    && entry.utility <= 0
                    && entry_age_exceeds_days(entry, now_dt, STALE_RESEARCH_DAYS);
                let is_ttl_expired = is_episodic_ttl || is_research_ttl;
                let is_chronic_ignored = entry.expansions == 0
                    && entry.exposures >= HYGIENE_DECAY_EXPOSURES_THRESHOLD
                    && entry.utility <= 0;
                let is_neg_utility = entry.utility <= HYGIENE_NEGATIVE_UTILITY_FLOOR;
                if is_neg_utility || is_ttl_expired || is_chronic_ignored {
                    entry.invalidated_at = Some(now.clone());
                    entry.superseded_by = Some(if is_neg_utility {
                        "auto:negative-utility".to_owned()
                    } else if is_ttl_expired {
                        "auto:ttl-expired".to_owned()
                    } else {
                        "auto:unexpanded-decay".to_owned()
                    });
                    entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
                    report.decayed_invalidated += 1;
                    file_touched = true;
                    continue;
                }
            }

            let mut entry_changed = false;
            if entry.summary.as_deref().is_none_or(|s| s.trim().is_empty())
                && entry.text.trim().chars().count() > MAX_ENTRY_SUMMARY_CHARS
            {
                entry.summary = Some(entry.effective_summary());
                report.summaries_backfilled += 1;
                entry_changed = true;
            }
            if entry.paths.is_empty() {
                let inferred = infer_path_globs_from_text(&entry.text);
                if !inferred.is_empty() {
                    entry.paths = inferred;
                    report.paths_inferred += 1;
                    entry_changed = true;
                }
            }
            if entry_changed {
                // Passive metadata backfill (`summary`/`paths`) does not advance `updated_at`,
                // ensuring peer soft-invalidations or tombstones never resurrect during LWW sync.
                file_touched = true;
            }
        }

        if file_touched {
            let header = if preamble.trim().is_empty() {
                default_header(&project, &bucket, false)
            } else {
                preamble
            };
            write_atomic(
                &root.join(rel),
                &format_markdown_document(&header, &entries),
            )?;
        }
    }
    Ok(report)
}

fn mutate_entry_by_id<F>(root: &Path, target_id: &str, mutator: F) -> Result<MemoryEntry>
where
    F: Fn(&mut MemoryEntry),
{
    if !root.exists() {
        return Err("MEMORY_ENTRY_NOT_FOUND".into());
    }
    let _lock = acquire_sync_lock(root)?;
    let local_map = collect_local_markdown(root);

    // Search active files first; fall back to archive files if only present there.
    let mut active_rels = Vec::new();
    let mut archive_rels = Vec::new();
    for rel in local_map.keys() {
        if is_archive_rel_path(rel) {
            archive_rels.push(rel.clone());
        } else {
            active_rels.push(rel.clone());
        }
    }

    let mut updated_entry: Option<MemoryEntry> = None;
    for rel_group in [active_rels, archive_rels] {
        for rel in rel_group {
            let Some(raw) = local_map.get(&rel) else {
                continue;
            };
            let (project, bucket) = infer_project_bucket_from_rel(&rel);
            let (preamble, mut entries) = parse_markdown_document(raw, &project, &bucket);
            let mut touched = false;
            for entry in &mut entries {
                if entry.id == target_id {
                    mutator(entry);
                    updated_entry = Some(entry.clone());
                    touched = true;
                }
            }
            if touched {
                let header = if preamble.trim().is_empty() {
                    default_header(&project, &bucket, is_archive_rel_path(&rel))
                } else {
                    preamble
                };
                write_atomic(
                    &root.join(&rel),
                    &format_markdown_document(&header, &entries),
                )?;
            }
        }
        if updated_entry.is_some() {
            break;
        }
    }

    updated_entry.ok_or_else(|| "MEMORY_ENTRY_NOT_FOUND".into())
}

fn is_archive_rel_path(rel: &str) -> bool {
    rel.starts_with("archive/") || rel.contains("/archive/")
}

/// Read and rank active (`deleted=0`) entries from global + project memory files.
pub fn read_entries(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    limit: usize,
) -> Vec<MemoryEntry> {
    read_entries_with_options(root, project, bucket, query, limit, false)
}

/// Read and rank entries from global + project memory files, optionally including `deleted=1` tombstones.
pub fn read_entries_with_options(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    limit: usize,
    include_deleted: bool,
) -> Vec<MemoryEntry> {
    read_entries_with_full_options(
        root,
        project,
        bucket,
        query,
        limit,
        include_deleted,
        include_deleted,
    )
}

/// Read and rank entries with independent control over `deleted=1` tombstones and bi-temporally
/// invalidated (`superseded_by` / `invalidated_at`) entries.
pub fn read_entries_with_full_options(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    limit: usize,
    include_deleted: bool,
    include_invalidated: bool,
) -> Vec<MemoryEntry> {
    let buckets: Vec<&str> = match bucket.and_then(|b| resolve_bucket(b).ok()) {
        Some(single) => vec![single],
        None => vec!["decisions", "research"],
    };
    let mut files: Vec<(String, &'static str, PathBuf)> = Vec::new();
    for b in &buckets {
        files.push(("global".to_owned(), *b, memory_file_path(root, None, b)));
    }
    if let Some(proj) = project
        .map(str::trim)
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
    {
        let clean = sanitize_project(proj);
        for b in &buckets {
            files.push((clean.clone(), *b, memory_file_path(root, Some(&clean), b)));
        }
    }
    let mut all = collect_ranked_entries_from_files_v2(
        files,
        project,
        query,
        None,
        include_deleted,
        include_invalidated,
    );
    all.truncate(limit.max(1));
    all
}

/// Read and rank active (`deleted=0` and non-invalidated) entries strictly within a whitelist of projects.
pub(crate) fn read_whitelist_entries(
    root: &Path,
    projects: &[String],
    primary_project: Option<&str>,
    query: Option<&str>,
    limit: usize,
) -> Vec<MemoryEntry> {
    let mut all = collect_ranked_whitelist_entries(root, projects, primary_project, query, false);
    all.truncate(limit.max(1));
    all
}

/// Read all active (`!deleted && !is_invalidated()`) entries for `project` across both live
/// (`projects/<project>/{decisions,research}.md`) and overflow-archived
/// (`projects/<project>/archive/{decisions,research}.md`) files without truncation, merging
/// duplicate IDs via `compare_entry_lww`.
pub(crate) fn read_project_active_and_archived_entries(
    root: &Path,
    project: &str,
) -> Vec<MemoryEntry> {
    let trimmed = project.trim();
    let scope = if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("global") {
        "global".to_owned()
    } else {
        sanitize_project(trimmed)
    };
    let mut by_id: BTreeMap<String, MemoryEntry> = BTreeMap::new();
    for bucket in ["decisions", "research"] {
        let active_path = if scope == "global" {
            memory_file_path(root, None, bucket)
        } else {
            memory_file_path(root, Some(&scope), bucket)
        };
        let archive_path = active_path
            .parent()
            .unwrap_or(root)
            .join("archive")
            .join(format!("{bucket}.md"));
        for path in [active_path, archive_path] {
            if let Ok(raw) = fs::read_to_string(&path) {
                let (_, entries) = parse_markdown_document(&raw, &scope, bucket);
                for entry in entries {
                    by_id
                        .entry(entry.id.clone())
                        .and_modify(|existing| {
                            if compare_entry_lww(&entry, existing).is_gt() {
                                *existing = entry.clone();
                            }
                        })
                        .or_insert(entry);
                }
            }
        }
    }
    by_id.into_values().filter(MemoryEntry::is_active).collect()
}

fn collect_ranked_scope_entries(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    include_deleted: bool,
) -> Vec<MemoryEntry> {
    let buckets: Vec<&str> = match bucket.and_then(|b| resolve_bucket(b).ok()) {
        Some(single) => vec![single],
        None => vec!["decisions", "research"],
    };

    let mut files: Vec<(String, &'static str, PathBuf)> = Vec::new();
    for b in &buckets {
        files.push(("global".to_owned(), *b, memory_file_path(root, None, b)));
    }
    if let Some(proj) = project
        .map(str::trim)
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
    {
        let clean = sanitize_project(proj);
        for b in &buckets {
            files.push((clean.clone(), *b, memory_file_path(root, Some(&clean), b)));
        }
    }

    collect_ranked_entries_from_files(files, project, query, include_deleted)
}

fn collect_ranked_whitelist_entries_with_workspace(
    root: &Path,
    projects: &[String],
    primary_project: Option<&str>,
    query: Option<&str>,
    workspace: Option<&Path>,
) -> Vec<MemoryEntry> {
    let files = build_whitelist_file_list(root, projects);
    collect_ranked_entries_from_files_v2(files, primary_project, query, workspace, false, false)
}

fn collect_ranked_whitelist_entries(
    root: &Path,
    projects: &[String],
    primary_project: Option<&str>,
    query: Option<&str>,
    include_deleted: bool,
) -> Vec<MemoryEntry> {
    let files = build_whitelist_file_list(root, projects);
    collect_ranked_entries_from_files(files, primary_project, query, include_deleted)
}

fn build_whitelist_file_list(
    root: &Path,
    projects: &[String],
) -> Vec<(String, &'static str, PathBuf)> {
    if projects.is_empty() {
        return Vec::new();
    }
    let buckets = ["decisions", "research"];
    let mut seen_scopes: BTreeSet<String> = BTreeSet::new();
    let mut files: Vec<(String, &'static str, PathBuf)> = Vec::new();

    for raw_proj in projects {
        let trimmed = raw_proj.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.eq_ignore_ascii_case("global") {
            if seen_scopes.insert("global".to_owned()) {
                for b in buckets {
                    files.push(("global".to_owned(), b, memory_file_path(root, None, b)));
                }
            }
        } else {
            let clean = sanitize_project(trimmed);
            if seen_scopes.insert(clean.clone()) {
                for b in buckets {
                    files.push((clean.clone(), b, memory_file_path(root, Some(&clean), b)));
                }
            }
        }
    }
    files
}

fn collect_ranked_entries_from_files(
    files: Vec<(String, &'static str, PathBuf)>,
    project: Option<&str>,
    query: Option<&str>,
    include_deleted: bool,
) -> Vec<MemoryEntry> {
    collect_ranked_entries_from_files_v2(
        files,
        project,
        query,
        None,
        include_deleted,
        include_deleted,
    )
}

fn collect_ranked_entries_from_files_v2(
    files: Vec<(String, &'static str, PathBuf)>,
    project: Option<&str>,
    query: Option<&str>,
    workspace: Option<&Path>,
    include_deleted: bool,
    include_invalidated: bool,
) -> Vec<MemoryEntry> {
    let mut by_id: BTreeMap<String, MemoryEntry> = BTreeMap::new();
    for (proj_name, b, path) in files {
        if let Ok(raw) = fs::read_to_string(&path) {
            let (_, entries) = parse_markdown_document(&raw, &proj_name, b);
            for entry in entries {
                by_id
                    .entry(entry.id.clone())
                    .and_modify(|existing| {
                        if compare_entry_lww(&entry, existing).is_gt() {
                            *existing = entry.clone();
                        }
                    })
                    .or_insert(entry);
            }
        }
    }

    let mut all: Vec<MemoryEntry> = by_id
        .into_values()
        .filter(|e| (include_deleted || !e.deleted) && (include_invalidated || !e.is_invalidated()))
        .collect();

    let raw_query = query.unwrap_or("");
    let query_tokens: Vec<String> = query
        .map(workspace_memory::extract_keywords)
        .unwrap_or_default()
        .into_iter()
        .map(|t| t.to_ascii_lowercase())
        .collect();

    all.sort_by(|a, b| {
        let sa = relevance_score_with_context(a, project, &query_tokens, workspace, raw_query);
        let sb = relevance_score_with_context(b, project, &query_tokens, workspace, raw_query);
        sb.cmp(&sa)
            .then_with(|| compare_timestamps(b.effective_updated_at(), a.effective_updated_at()))
            .then_with(|| compare_timestamps(&b.timestamp, &a.timestamp))
            .then_with(|| a.id.cmp(&b.id))
    });
    all
}

struct PromptRenderOutcome {
    rendered_text: String,
    used_chars: usize,
    active_count: usize,
    included_ids: Vec<String>,
    truncated_ids: Vec<String>,
}

fn build_prompt_render(
    root: &Path,
    project: Option<&str>,
    query: Option<&str>,
    max_chars: usize,
) -> PromptRenderOutcome {
    let entries = collect_ranked_scope_entries(root, project, None, query, false);
    format_prompt_render(entries, max_chars)
}

fn format_prompt_render(entries: Vec<MemoryEntry>, max_chars: usize) -> PromptRenderOutcome {
    format_prompt_render_with_header(
        entries,
        "[Loop Shared Memory — cross-host decisions & research]",
        max_chars,
    )
}

fn format_prompt_render_with_header(
    entries: Vec<MemoryEntry>,
    header: &str,
    max_chars: usize,
) -> PromptRenderOutcome {
    let active_count = entries.len();
    if entries.is_empty() {
        return PromptRenderOutcome {
            rendered_text: String::new(),
            used_chars: 0,
            active_count: 0,
            included_ids: Vec::new(),
            truncated_ids: Vec::new(),
        };
    }

    let header_chars = header.chars().count();
    let mut lines = vec![header.to_owned()];
    let mut used = header_chars;
    let mut included_ids = Vec::new();
    let mut truncated_ids = Vec::new();
    let mut saturated = max_chars <= header_chars;

    for entry in entries {
        if saturated || included_ids.len() >= MAX_ACTIVE_ENTRIES_PER_FILE {
            saturated = true;
            truncated_ids.push(entry.id);
            continue;
        }
        let day = entry.timestamp.get(..10).unwrap_or("unknown");
        let scope = if entry.project == "global" {
            "global".to_owned()
        } else {
            format!("{}/{}", entry.project, entry.bucket)
        };
        let line = format!("- [{day} · {} · {scope}] {}", entry.host, entry.text);
        let line_chars = line.chars().count();
        if used + 1 + line_chars > max_chars {
            saturated = true;
            truncated_ids.push(entry.id);
            continue;
        }
        used += 1 + line_chars;
        lines.push(line);
        included_ids.push(entry.id);
    }

    if included_ids.is_empty() {
        PromptRenderOutcome {
            rendered_text: String::new(),
            used_chars: 0,
            active_count,
            included_ids,
            truncated_ids,
        }
    } else {
        let rendered_text = lines.join("\n");
        let used_chars = rendered_text.chars().count();
        PromptRenderOutcome {
            rendered_text,
            used_chars,
            active_count,
            included_ids,
            truncated_ids,
        }
    }
}

/// Format a compact `[Loop Shared Memory]` context block ready to prepend to a fresh task prompt.
/// Always filters `deleted=1` tombstones.
pub fn render_prompt_context(
    root: &Path,
    project: Option<&str>,
    prompt: &str,
    max_chars: usize,
) -> Option<String> {
    let outcome = build_prompt_render(root, project, Some(prompt), max_chars);
    (!outcome.included_ids.is_empty()).then_some(outcome.rendered_text)
}

/// Render a structured JSON preview of prompt memory injection and truncation metrics for UI / MCP.
pub fn render_prompt_preview(root: &Path, project: Option<&str>, max_chars: usize) -> Value {
    render_prompt_preview_with_query(root, project, None, max_chars)
}

/// Render a structured JSON preview of prompt memory injection with an optional ranking query.
pub fn render_prompt_preview_with_query(
    root: &Path,
    project: Option<&str>,
    query: Option<&str>,
    max_chars: usize,
) -> Value {
    let outcome = build_prompt_render(root, project, query, max_chars);
    let truncated_count = outcome.truncated_ids.len();
    json!({
        "rendered_text": outcome.rendered_text,
        "used_chars": outcome.used_chars,
        "max_chars": max_chars,
        "active_count": outcome.active_count,
        "max_active_entries": MAX_ACTIVE_ENTRIES_PER_FILE,
        "truncated_count": truncated_count,
        "included_ids": outcome.included_ids,
        "truncated_ids": outcome.truncated_ids,
    })
}

/// Format the compact `[Loop Global Iron Rules]` block from `global/` entries under its own
/// independent budget (`DEFAULT_GLOBAL_IRON_RULES_CHARS`). Always filters `deleted=1` tombstones.
pub fn render_global_iron_rules_context(
    root: &Path,
    prompt: &str,
    max_chars: usize,
) -> Option<String> {
    let global_scope = vec!["global".to_owned()];
    let entries = collect_ranked_whitelist_entries(root, &global_scope, None, Some(prompt), false);
    let outcome = format_prompt_render_with_header(entries, GLOBAL_IRON_RULES_HEADER, max_chars);
    (!outcome.included_ids.is_empty()).then_some(outcome.rendered_text)
}

/// Format a compact `[Loop Shared Memory]` context block strictly from a capsule's
/// `memory_projects` whitelist. Always filters `deleted=1` tombstones.
pub fn render_prompt_context_for_projects(
    root: &Path,
    projects: &[String],
    primary_project: Option<&str>,
    prompt: &str,
    max_chars: usize,
) -> Option<String> {
    let entries =
        collect_ranked_whitelist_entries(root, projects, primary_project, Some(prompt), false);
    let outcome = format_prompt_render(entries, max_chars);
    (!outcome.included_ids.is_empty()).then_some(outcome.rendered_text)
}

/// Section header prefix injected when a Memory Capsule is active.
pub const ACTIVE_MEMORY_CAPSULE_PREFIX: &str = "[Active Memory Capsule:";

/// Section header injected into fresh prompts when `<repo_root>/FACTS.md` exists.
pub const LIVE_REPO_FACTS_HEADER: &str = "[Live Repo Facts (FACTS.md)]";
/// Section header injected with deterministic 2-level workspace directory skeleton.
pub const WORKSPACE_LAYOUT_HEADER: &str = "[Workspace Layout]";
/// Trailing UI entry-point context block injected by `Loop.app` surfaces (e.g. Design Preview Mode).
pub const ENTRY_CONTEXT_HEADER: &str = "[Loop Entry Context]";

/// Concise unified runtime contract injected into fresh task prompts so agents in any
/// workspace converge onto `loop-exp` / `loop-job`, live `FACTS.md`, and Repo Steward hygiene.
pub const RUNTIME_CAPABILITIES_BLOCK: &str = "\
[Loop Runtime Capabilities]
- Experiment & backtest spine (`loop-exp`): launch all backtests, replays (`hft-replay`/`orion-sim`), parameter sweeps, OOS checks, and model training via `loop-exp run --name \"<title>\" --tag <tag> --hypothesis \"<text>\" [--preflight \"<1-shard/dry-run smoke cmd>\"] [--detach] -- <cmd>` (gate multi-minute 20-core runs with `--preflight` so CLI/schema bugs fail fast before registering a job; auto-provisions `LOOP_EXP_PROGRESS_FILE` & `LOOP_EXP_METRICS_FILE`). Query/compare/annotate history via `loop-exp list|show|compare|note`.
- Generic long-job spine (`loop-job`): use `loop-job run --name \"<title>\" [--preflight \"<fast smoke cmd>\"] [--detach] -- <cmd>` ONLY for genuinely long non-experiment tasks (>60s cold release builds, bulk data preprocessing, tape sealing, ops); run fast unit tests (`cargo check`, `cargo test --lib`) and short scripts directly in synchronous shell instead of wrapping them in `loop-job`. Reuse `loop-exp` / `loop-job` instead of ad-hoc polling loops or separate status files.
- Design Preview browser (`loop-job preview`): to open, switch, or reload a local dev server or web page directly inside Loop.app's embedded Design Preview window (from any chat or Design Preview entry point), run `loop-job preview open <url_or_port> [--pane <uuid>] [--viewport desktop|tablet|mobile]` (e.g. `loop-job preview open :3003`) or `loop-job preview reload [--pane <uuid>]`; never invoke macOS `open` to launch an external browser unless explicitly requested.
- Live repo snapshot (`[Live Repo Facts (FACTS.md)]`): automatically maintained in the background by Loop (JEV fact-change gate + DeepSeek in-place rewrite). Trust the paths, core modules, versions, and conclusions in `FACTS.md` to skip cold-start repo exploration (avoid redundant `ls`/`find` scans); do NOT manually append dated logs to `FACTS.md`, and do NOT put volatile runtime state into `AGENTS.md`.
- Repo Steward & worktree hygiene: develop directly in your assigned workspace by default; NEVER create ad-hoc `git worktree` directories (e.g. `.claude/worktrees/`) on your own. If you need branch isolation in the main repo and want Loop to automatically archive to `/cold`, merge back into `main`, and delete the branch upon task completion, name the branch `loop-auto/<slug>` and leave the working tree clean/committed; use ordinary branch names (`fix/*`, `feat/*`) only when you intentionally want to keep the branch for manual review. If Loop assigned you an isolated worktree, leave changes clean/committed before finishing—Loop's Repo Steward automatically archives non-empty worktrees to `/cold` before merging back to the main branch and removing the worktree.
- Structured & binary artifact inspection (`loop-pi-kit` on Pi CLI): always call `inspect_artifact` before writing `jq`/Python queries against unfamiliar `.json`, `.jsonl`, `.zst`, `.omfm`, `.osig`, or `.film` files so you never guess nested keys or zstd streaming frame headers, and batch multi-file read-only probes via `codemode`; prefer workspace `.venv/bin/python` when present.
- Read-only audit isolation (`read_only: true` / `LOOP_READONLY=1`): when `LOOP_READONLY=1` is active (Campaign Critic rounds or `loop_submit_task(..., read_only: true)`), file-mutating tools (`write`/`edit`) are excluded and mutating shell/redirection/git commands are hard-blocked at the runtime boundary.";

/// Provider-tailored runtime contract for non-Pi providers (`agy`, `claude`), omitting Pi-only
/// `loop-pi-kit` (`inspect_artifact` / `codemode`) phantom tool instructions.
pub const RUNTIME_CAPABILITIES_BLOCK_NON_PI: &str = "\
[Loop Runtime Capabilities]
- Experiment & backtest spine (`loop-exp`): launch all backtests, replays (`hft-replay`/`orion-sim`), parameter sweeps, OOS checks, and model training via `loop-exp run --name \"<title>\" --tag <tag> --hypothesis \"<text>\" [--preflight \"<1-shard/dry-run smoke cmd>\"] [--detach] -- <cmd>` (gate multi-minute 20-core runs with `--preflight` so CLI/schema bugs fail fast before registering a job; auto-provisions `LOOP_EXP_PROGRESS_FILE` & `LOOP_EXP_METRICS_FILE`). Query/compare/annotate history via `loop-exp list|show|compare|note`.
- Generic long-job spine (`loop-job`): use `loop-job run --name \"<title>\" [--preflight \"<fast smoke cmd>\"] [--detach] -- <cmd>` ONLY for genuinely long non-experiment tasks (>60s cold release builds, bulk data preprocessing, tape sealing, ops); run fast unit tests (`cargo check`, `cargo test --lib`) and short scripts directly in synchronous shell instead of wrapping them in `loop-job`. Reuse `loop-exp` / `loop-job` instead of ad-hoc polling loops or separate status files.
- Design Preview browser (`loop-job preview`): to open, switch, or reload a local dev server or web page directly inside Loop.app's embedded Design Preview window (from any chat or Design Preview entry point), run `loop-job preview open <url_or_port> [--pane <uuid>] [--viewport desktop|tablet|mobile]` (e.g. `loop-job preview open :3003`) or `loop-job preview reload [--pane <uuid>]`; never invoke macOS `open` to launch an external browser unless explicitly requested.
- Live repo snapshot (`[Live Repo Facts (FACTS.md)]`): automatically maintained in the background by Loop (JEV fact-change gate + DeepSeek in-place rewrite). Trust the paths, core modules, versions, and conclusions in `FACTS.md` to skip cold-start repo exploration (avoid redundant `ls`/`find` scans); do NOT manually append dated logs to `FACTS.md`, and do NOT put volatile runtime state into `AGENTS.md`.
- Repo Steward & worktree hygiene: develop directly in your assigned workspace by default; NEVER create ad-hoc `git worktree` directories (e.g. `.claude/worktrees/`) on your own. If you need branch isolation in the main repo and want Loop to automatically archive to `/cold`, merge back into `main`, and delete the branch upon task completion, name the branch `loop-auto/<slug>` and leave the working tree clean/committed; use ordinary branch names (`fix/*`, `feat/*`) only when you intentionally want to keep the branch for manual review. If Loop assigned you an isolated worktree, leave changes clean/committed before finishing—Loop's Repo Steward automatically archives non-empty worktrees to `/cold` before merging back to the main branch and removing the worktree.
- Artifact & script hygiene: call `loop_inspect_artifact` (or shell `loop-job inspect <path>`) before writing Python/`jq`/Rust queries against unfamiliar `.json`, `.jsonl`, `.zst`, `.parquet`, `.sqlite3`, `.omfm`, or `.film` artifacts so you never guess dict-vs-list layouts or self-embedded `*_sha256` fields; prefer workspace `.venv/bin/python` with quoted heredocs (`python3 - <<'PY' ... PY`) instead of `python3 -c` one-liners.
- Read-only audit isolation (`read_only: true` / `LOOP_READONLY=1`): when `LOOP_READONLY=1` is active (Campaign Critic rounds or `loop_submit_task(..., read_only: true)`), file-mutating tools (`write`/`edit`) are excluded and mutating shell/redirection/git commands are hard-blocked at the runtime boundary.";

pub fn runtime_capabilities_block_for_provider(provider: Option<&str>) -> &'static str {
    match provider.map(str::trim).filter(|p| !p.is_empty()) {
        Some(p) if !p.eq_ignore_ascii_case("pi") => RUNTIME_CAPABILITIES_BLOCK_NON_PI,
        _ => RUNTIME_CAPABILITIES_BLOCK,
    }
}

pub fn render_live_repo_facts_block(workspace: &Path) -> Option<String> {
    let body = crate::engine::repo_steward::read_live_repo_facts(workspace)?;
    Some(format!("{LIVE_REPO_FACTS_HEADER}\n{body}"))
}

pub fn render_workspace_layout_block(workspace: &Path) -> Option<String> {
    let body = crate::engine::repo_steward::read_workspace_layout_snapshot(workspace)?;
    Some(format!("{WORKSPACE_LAYOUT_HEADER}\n{body}"))
}

/// Compose a prompt with `[Loop Shared Memory]` and `[Loop Runtime Capabilities]` injected before the user task.
pub fn inject_memory_into_prompt(
    root: &Path,
    project: Option<&str>,
    prompt: &str,
    max_chars: usize,
) -> String {
    inject_memory_into_prompt_with_workspace(root, project, None, prompt, max_chars)
}

/// Section header prefix for V2 progressive-disclosure L1 Memory & Skill Index.
pub const MEMORY_INDEX_HEADER_PREFIX: &str = "[Loop Memory Index";
pub const MEMORY_INDEX_HEADER: &str =
    "[Loop Memory Index — call loop_memory_expand(ids) for full details]";
/// Compact character budget for V2 L1 Memory & Skill Index (~6–8 1-line index items).
pub const DEFAULT_MEMORY_INDEX_CHARS: usize = 600;
pub const MAX_MEMORY_INDEX_ITEMS: usize = 8;
pub const MAX_FALSIFIED_INLINE_ITEMS: usize = 2;
const MAX_HIGH_UTILITY_GENERAL_GUARDRAILS: usize = 2;

/// Structured result of V2 progressive-disclosure prompt composition.
#[derive(Clone, Debug, Default)]
pub struct CapsulePromptInjection {
    pub effective_prompt: String,
    pub exposed_memory_ids: Vec<String>,
    pub inlined_skill_ids: Vec<String>,
    pub indexed_skill_ids: Vec<String>,
}

/// Terminal outcome signal used to update memory/skill utility scores.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OutcomePolarity {
    Positive(i32),
    Negative(i32),
    Neutral,
}

impl OutcomePolarity {
    pub fn delta(self) -> i32 {
        match self {
            Self::Positive(v) => v.max(1),
            Self::Negative(v) => -(v.abs().max(1)),
            Self::Neutral => 0,
        }
    }
}

/// Render a compact (~320–440 char) `[Loop Runtime Capabilities]` block tailored to `(provider, read_only)`.
pub fn render_compact_runtime_capabilities(provider: Option<&str>, read_only: bool) -> String {
    let is_pi = provider
        .map(str::trim)
        .is_some_and(|p| p.eq_ignore_ascii_case("pi"));
    let mut lines = vec!["[Loop Runtime Capabilities]".to_owned()];
    if read_only {
        lines.push(
            "- Read-only isolation (`LOOP_READONLY=1`): `write`/`edit` and mutating shell/git commands are hard-blocked."
                .to_owned(),
        );
        lines.push(
            "- Context & memory: trust `[Live Repo Facts (FACTS.md)]` to skip cold-start scans; call `loop_memory_expand(ids)` for any `[Loop Memory Index]` item you need in full."
                .to_owned(),
        );
    } else {
        lines.push(
            "- Long workloads: backtests/replays/sweeps/training MUST use `loop-exp run --name \"<title>\" --tag <tag> --hypothesis \"<text>\" [--preflight \"<smoke>\"] -- <cmd>`; builds/dataprep/ops (>30s) use `loop-job run --name \"<title>\" [--preflight \"<smoke>\"] -- <cmd>`."
                .to_owned(),
        );
        lines.push(
            "- Repo & memory: trust `[Live Repo Facts (FACTS.md)]` (no manual log appends or ad-hoc `.claude/worktrees/`; use `loop-auto/<slug>` for auto `/cold` archive + merge); call `loop_memory_expand(ids)` to fetch full `[Loop Memory Index]` items on demand."
                .to_owned(),
        );
    }
    if is_pi {
        lines.push(
            "- Pi artifacts (`loop-pi-kit`): call `inspect_artifact` (or `loop_inspect_artifact`) before querying unfamiliar `.json`/`.jsonl`/`.zst`/`.parquet`/`.sqlite3`/`.omfm`/`.film` files; batch read probes via `codemode`."
                .to_owned(),
        );
    } else if read_only {
        lines.push(
            "- Artifact probe: call `loop_inspect_artifact` (or `loop-job inspect <path>`) before querying unfamiliar `.json`/`.jsonl`/`.zst`/`.parquet`/`.sqlite3`/`.omfm`/`.film` files."
                .to_owned(),
        );
    } else {
        lines.push(
            "- Artifact & script hygiene: call `loop_inspect_artifact` (or `loop-job inspect <path>`) before querying unfamiliar `.json`/`.jsonl`/`.zst`/`.parquet`/`.sqlite3`/`.omfm`/`.film` files; prefer workspace `.venv/bin/python` with quoted heredocs, and run fast `cargo check` / `cargo test --lib` directly without `loop-job`."
                .to_owned(),
        );
    }
    lines.push(
        "- Design Preview: drive Loop.app's preview pane via `loop-job preview open <url|port> [--pane <id>]` or `loop-job preview reload` (avoid OS `open`)."
            .to_owned(),
    );
    lines.join("\n")
}

fn has_relevance_path_candidates(workspace: Option<&Path>, prompt: &str) -> bool {
    if !crate::engine::capsules::extract_prompt_path_candidates(prompt).is_empty() {
        return true;
    }
    if let Some(ws) = workspace
        && let Some(git_root) = workspace_memory::enclosing_git_root(ws)
        && let Ok(rel) = ws.strip_prefix(&git_root)
    {
        return !rel.to_string_lossy().trim_matches('/').is_empty();
    }
    false
}

fn entry_matches_query_or_paths(
    entry: &MemoryEntry,
    query_tokens: &[String],
    workspace: Option<&Path>,
    prompt: &str,
) -> (bool, bool) {
    let token_hit = if query_tokens.is_empty() {
        false
    } else {
        let hay = match entry.summary.as_deref() {
            Some(s) => format!("{s} {}", entry.text).to_ascii_lowercase(),
            None => entry.text.to_ascii_lowercase(),
        };
        query_tokens.iter().any(|tok| hay.contains(tok.as_str()))
    };
    let path_hit = !entry.paths.is_empty()
        && crate::engine::capsules::any_path_glob_matches(&entry.paths, workspace, prompt);
    (token_hit, path_hit)
}

fn format_memory_index_block(
    entries: Vec<MemoryEntry>,
    deferred_skills: &[crate::engine::capsules::CapsuleSkill],
    workspace: Option<&Path>,
    prompt: &str,
    index_budget_chars: usize,
) -> (Option<String>, Vec<String>, Vec<String>) {
    if entries.is_empty() && deferred_skills.is_empty() {
        return (None, Vec::new(), Vec::new());
    }
    let query_tokens: Vec<String> = workspace_memory::extract_keywords(prompt)
        .into_iter()
        .map(|t| t.to_ascii_lowercase())
        .collect();
    let has_relevance_context =
        !query_tokens.is_empty() || has_relevance_path_candidates(workspace, prompt);

    let mut lines = vec![MEMORY_INDEX_HEADER.to_owned()];
    let mut used = MEMORY_INDEX_HEADER.chars().count();
    let mut exposed_mem_ids = Vec::new();
    let mut indexed_skill_ids = Vec::new();

    // 1. Auto-inline up to 2 keyword/path-matched `[FALSIFIED]` dead-end warnings so workers never repeat them.
    let mut falsified_inlined = 0usize;
    let mut remaining_entries = Vec::with_capacity(entries.len());
    for entry in entries {
        if entry.is_falsified() {
            let (token_hit, path_hit) =
                entry_matches_query_or_paths(&entry, &query_tokens, workspace, prompt);
            let matched = !has_relevance_context || token_hit || path_hit;
            if !matched {
                continue;
            }
            if falsified_inlined < MAX_FALSIFIED_INLINE_ITEMS {
                let scope = if entry.project == "global" {
                    "global".to_owned()
                } else {
                    format!("{}/{}", entry.project, entry.bucket)
                };
                let line = format!("- [FALSIFIED · m:{} | {scope}] {}", entry.id, entry.text);
                let line_chars = line.chars().count();
                if used + 1 + line_chars <= index_budget_chars + 240 {
                    used += 1 + line_chars;
                    lines.push(line);
                    exposed_mem_ids.push(entry.id);
                    falsified_inlined += 1;
                    continue;
                }
            }
        }
        remaining_entries.push(entry);
    }

    // 2. Compact 1-line index items (`- [m:<id> | <proj>/<bucket> | ★<utility>] <summary>`)
    //    Hard relevance gate: when query tokens or path candidates exist, normal entries must match
    //    at least 1 query token or path glob (except up to 2 `utility >= 3 && paths.is_empty()`
    //    high-utility general guardrails).
    let mut fallback_general_guardrails = 0usize;
    for entry in remaining_entries {
        if exposed_mem_ids.len() >= MAX_MEMORY_INDEX_ITEMS {
            break;
        }
        let mut is_fallback_guardrail = false;
        if has_relevance_context {
            let (token_hit, path_hit) =
                entry_matches_query_or_paths(&entry, &query_tokens, workspace, prompt);
            if !(token_hit || path_hit) {
                if entry.utility >= 3
                    && entry.paths.is_empty()
                    && fallback_general_guardrails < MAX_HIGH_UTILITY_GENERAL_GUARDRAILS
                {
                    is_fallback_guardrail = true;
                } else {
                    continue;
                }
            }
        }
        let scope = if entry.project == "global" {
            "global".to_owned()
        } else {
            format!("{}/{}", entry.project, entry.bucket)
        };
        let util_tag = if entry.utility > 0 {
            format!(" | ★{}", entry.utility)
        } else {
            String::new()
        };
        let line = format!(
            "- [m:{} | {scope}{util_tag}] {}",
            entry.id,
            entry.effective_summary()
        );
        let line_chars = line.chars().count();
        if used + 1 + line_chars > index_budget_chars {
            continue;
        }
        if is_fallback_guardrail {
            fallback_general_guardrails += 1;
        }
        used += 1 + line_chars;
        lines.push(line);
        exposed_mem_ids.push(entry.id);
    }

    // 3. Deferred capsule skills listed as 1-line pointers (`- [s:<id> | skill] <title>`)
    for skill in deferred_skills {
        let path_tag = if skill.paths.is_empty() {
            String::new()
        } else {
            format!(" | paths:{}", skill.paths[0])
        };
        let line = format!("- [s:{} | skill{path_tag}] {}", skill.id, skill.title);
        let line_chars = line.chars().count();
        if used + 1 + line_chars > index_budget_chars + 180 {
            break;
        }
        used += 1 + line_chars;
        lines.push(line);
        indexed_skill_ids.push(skill.id.clone());
    }

    if exposed_mem_ids.is_empty() && indexed_skill_ids.is_empty() {
        (None, Vec::new(), Vec::new())
    } else {
        (Some(lines.join("\n")), exposed_mem_ids, indexed_skill_ids)
    }
}

/// Compose a V2 progressive-disclosure prompt with L0 Core (`FACTS.md` + path-scoped capsule rules +
/// provider/read_only-tailored runtime capabilities) and L1 `[Loop Memory Index]`.
#[allow(clippy::too_many_arguments)]
pub fn compose_capsule_prompt_v2(
    root: &Path,
    project: Option<&str>,
    workspace: Option<&Path>,
    capsule: Option<&crate::engine::capsules::MemoryCapsule>,
    bare_mode: bool,
    known_workspaces: &[workspace_memory::WorkspaceMemoryRow],
    prompt: &str,
    max_chars: usize,
    provider: Option<&str>,
    read_only: bool,
) -> CapsulePromptInjection {
    let lead = prompt.trim_start();
    if lead.starts_with(GLOBAL_IRON_RULES_HEADER)
        || lead.starts_with("[Loop Global Iron Rules")
        || lead.starts_with("[Loop Shared Memory")
        || lead.starts_with(MEMORY_INDEX_HEADER_PREFIX)
        || lead.starts_with(ACTIVE_MEMORY_CAPSULE_PREFIX)
        || lead.starts_with(LIVE_REPO_FACTS_HEADER)
        || lead.starts_with(WORKSPACE_LAYOUT_HEADER)
        || lead.starts_with("[Loop Runtime Capabilities]")
        || find_standalone_line_marker(lead, "[User Task]", 0).is_some_and(|(s, _)| s == 0)
        || bare_mode
    {
        return CapsulePromptInjection {
            effective_prompt: prompt.to_owned(),
            ..Default::default()
        };
    }
    let facts_block = workspace.and_then(render_live_repo_facts_block);
    let layout_block = workspace.and_then(render_workspace_layout_block);
    let index_budget = max_chars.min(DEFAULT_MEMORY_INDEX_CHARS).max(320);

    let Some(cap) = capsule else {
        let mut scopes = vec!["global".to_owned()];
        if let Some(proj) = project
            .map(str::trim)
            .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
        {
            scopes.push(sanitize_project(proj));
        }
        let ranked_entries = collect_ranked_whitelist_entries_with_workspace(
            root,
            &scopes,
            project,
            Some(prompt),
            workspace,
        );
        let (index_block, exposed_memory_ids, indexed_skill_ids) =
            format_memory_index_block(ranked_entries, &[], workspace, prompt, index_budget);

        let mut sections: Vec<String> = Vec::with_capacity(5);
        if let Some(idx) = index_block {
            sections.push(idx);
        }
        if let Some(facts) = facts_block {
            sections.push(facts);
        }
        if let Some(layout) = layout_block {
            sections.push(layout);
        }
        sections.push(render_compact_runtime_capabilities(provider, read_only));
        sections.push(format!("[User Task]\n{prompt}"));
        return CapsulePromptInjection {
            effective_prompt: sections.join("\n\n"),
            exposed_memory_ids,
            inlined_skill_ids: Vec::new(),
            indexed_skill_ids,
        };
    };

    let domain_projects: Vec<String> = cap
        .memory_projects
        .iter()
        .filter(|p| !p.trim().eq_ignore_ascii_case("global"))
        .cloned()
        .collect();
    let ranked_entries = if domain_projects.is_empty() {
        Vec::new()
    } else {
        collect_ranked_whitelist_entries_with_workspace(
            root,
            &domain_projects,
            project,
            Some(prompt),
            workspace,
        )
    };
    let cap_root = crate::engine::capsules::capsules_root_for_memory_root(root);
    let cap_render = crate::engine::capsules::render_capsule_v2_for_prompt_with_provider(
        Some(&cap_root),
        cap,
        workspace,
        known_workspaces,
        facts_block.is_some(),
        prompt,
        provider,
    );
    let (index_block, exposed_memory_ids, indexed_skill_ids) = format_memory_index_block(
        ranked_entries,
        &cap_render.deferred_skills,
        workspace,
        prompt,
        index_budget,
    );

    if !cfg!(test) && !cap_render.inlined_skill_ids.is_empty() {
        let cap_root_bg = cap_root.clone();
        let cap_id = cap.id.clone();
        let hit_ids = cap_render.inlined_skill_ids.clone();
        std::thread::spawn(move || {
            let _ = crate::engine::capsules::record_skill_hits(&cap_root_bg, &cap_id, &hit_ids);
        });
    }

    let mut sections: Vec<String> = Vec::with_capacity(6);
    sections.push(cap_render.block);
    if let Some(idx) = index_block {
        sections.push(idx);
    }
    if let Some(facts) = facts_block {
        sections.push(facts);
    }
    if let Some(layout) = layout_block {
        sections.push(layout);
    }
    sections.push(render_compact_runtime_capabilities(provider, read_only));
    sections.push(format!("[User Task]\n{prompt}"));

    CapsulePromptInjection {
        effective_prompt: sections.join("\n\n"),
        exposed_memory_ids,
        inlined_skill_ids: cap_render.inlined_skill_ids,
        indexed_skill_ids,
    }
}

/// Compose a prompt with progressive-disclosure Capsule V2 context:
/// 1. `[Loop Global Iron Rules]` (only when `global/` is non-empty)
/// 2. `[Active Memory Capsule: <name>]` (path-scoped rules + active ledger)
/// 3. `[Loop Memory Index]` (1-line summaries + deferred skills + matched `[FALSIFIED]` alerts)
/// 4. `[Live Repo Facts (FACTS.md)]` + compact `[Loop Runtime Capabilities]`
#[allow(clippy::too_many_arguments)]
pub fn inject_memory_into_prompt_with_capsule(
    root: &Path,
    project: Option<&str>,
    workspace: Option<&Path>,
    capsule: Option<&crate::engine::capsules::MemoryCapsule>,
    bare_mode: bool,
    known_workspaces: &[workspace_memory::WorkspaceMemoryRow],
    prompt: &str,
    max_chars: usize,
) -> String {
    inject_memory_into_prompt_with_capsule_for_provider(
        root,
        project,
        workspace,
        capsule,
        bare_mode,
        known_workspaces,
        prompt,
        max_chars,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn inject_memory_into_prompt_with_capsule_for_provider(
    root: &Path,
    project: Option<&str>,
    workspace: Option<&Path>,
    capsule: Option<&crate::engine::capsules::MemoryCapsule>,
    bare_mode: bool,
    known_workspaces: &[workspace_memory::WorkspaceMemoryRow],
    prompt: &str,
    max_chars: usize,
    provider: Option<&str>,
) -> String {
    compose_capsule_prompt_v2(
        root,
        project,
        workspace,
        capsule,
        bare_mode,
        known_workspaces,
        prompt,
        max_chars,
        provider,
        false,
    )
    .effective_prompt
}

/// Batch-expand memory entries (`m:<id>` or `<id>`), capsule skills (`s:<id>`), and capsule ledgers
/// (`ledger:<capsule_id>`), recording explicit expansion hits on disk.
pub fn expand_memory_and_skills(
    memory_root: &Path,
    capsules_root: &Path,
    ids: &[String],
    capsule_id: Option<&str>,
) -> Result<Value> {
    let mut items = Vec::new();
    let mut not_found = Vec::new();
    let mut expanded_memory_ids = Vec::new();
    let mut expanded_skill_ids = Vec::new();

    for raw in ids.iter().take(32) {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(ledger_cap) = trimmed.strip_prefix("ledger:") {
            if let Ok(Some(ledger)) =
                crate::engine::capsules::load_capsule_ledger(capsules_root, ledger_cap)
            {
                items.push(json!({
                    "kind": "ledger",
                    "id": format!("ledger:{}", ledger.capsule_id),
                    "capsule_id": ledger.capsule_id,
                    "ledger": ledger,
                }));
            } else {
                not_found.push(trimmed.to_owned());
            }
            continue;
        }
        if trimmed.starts_with("s:") {
            if let Ok(Some((cap_id, skill))) =
                crate::engine::capsules::expand_skill_by_id(capsules_root, capsule_id, trimmed)
            {
                expanded_skill_ids.push(skill.id.clone());
                items.push(json!({
                    "kind": "skill",
                    "id": format!("s:{}", skill.id),
                    "skill_id": skill.id,
                    "capsule_id": cap_id,
                    "title": skill.title,
                    "body": skill.body,
                    "paths": skill.paths,
                    "always_on": skill.always_on,
                    "hits": skill.hits.saturating_add(1),
                    "utility_score": skill.utility_score,
                }));
            } else {
                not_found.push(trimmed.to_owned());
            }
            continue;
        }

        let clean_mem_id = trimmed.strip_prefix("m:").unwrap_or(trimmed).trim();
        if let Ok(entry) = record_entry_expansion(memory_root, clean_mem_id) {
            expanded_memory_ids.push(entry.id.clone());
            items.push(json!({
                "kind": "memory",
                "id": format!("m:{}", entry.id),
                "memory_id": entry.id,
                "project": entry.project,
                "bucket": entry.bucket,
                "tier": entry.effective_tier(),
                "timestamp": entry.timestamp,
                "updated_at": entry.effective_updated_at(),
                "host": entry.host,
                "task_ref": entry.task_ref,
                "summary": entry.effective_summary(),
                "text": entry.text,
                "paths": entry.paths,
                "utility": entry.utility,
                "expansions": entry.expansions,
                "deleted": entry.deleted,
                "invalidated_at": entry.invalidated_at,
                "superseded_by": entry.superseded_by,
            }));
        } else if let Ok(Some((cap_id, skill))) =
            crate::engine::capsules::expand_skill_by_id(capsules_root, capsule_id, clean_mem_id)
        {
            expanded_skill_ids.push(skill.id.clone());
            items.push(json!({
                "kind": "skill",
                "id": format!("s:{}", skill.id),
                "skill_id": skill.id,
                "capsule_id": cap_id,
                "title": skill.title,
                "body": skill.body,
                "paths": skill.paths,
                "always_on": skill.always_on,
                "hits": skill.hits.saturating_add(1),
                "utility_score": skill.utility_score,
            }));
        } else {
            not_found.push(trimmed.to_owned());
        }
    }

    Ok(json!({
        "items": items,
        "expanded_memory_ids": expanded_memory_ids,
        "expanded_skill_ids": expanded_skill_ids,
        "not_found": not_found,
    }))
}

fn record_entry_expansion(root: &Path, target_id: &str) -> Result<MemoryEntry> {
    mutate_entry_by_id(root, target_id, |entry| {
        entry.expansions = entry.expansions.saturating_add(1);
    })
}

/// Apply an in-place mutation across all active Markdown files under a single `.sync.lock` pass,
/// writing each touched file atomically once and returning the count of modified entries.
fn mutate_active_entries_batch<F>(root: &Path, mut mutator: F) -> Result<usize>
where
    F: FnMut(&mut MemoryEntry) -> bool,
{
    if !root.exists() {
        return Ok(0);
    }
    let _lock = acquire_sync_lock(root)?;
    let local_map = collect_local_markdown(root);
    let mut total_touched = 0usize;

    for (rel, raw) in &local_map {
        if is_archive_rel_path(rel) {
            continue;
        }
        let (project, bucket) = infer_project_bucket_from_rel(rel);
        let (preamble, mut entries) = parse_markdown_document(raw, &project, &bucket);
        let mut file_touched = false;
        for entry in &mut entries {
            if mutator(entry) {
                file_touched = true;
                total_touched += 1;
            }
        }
        if file_touched {
            let header = if preamble.trim().is_empty() {
                default_header(&project, &bucket, false)
            } else {
                preamble
            };
            write_atomic(
                &root.join(rel),
                &format_markdown_document(&header, &entries),
            )?;
        }
    }
    Ok(total_touched)
}

/// Bi-temporally invalidate outdated active entries by ID (`invalidated_at` + `superseded_by`),
/// keeping them auditable on disk while removing them from active prompt indices.
pub fn invalidate_entries_by_id(root: &Path, ids: &[String], superseded_by: &str) -> Result<usize> {
    if ids.is_empty() || !root.exists() {
        return Ok(0);
    }
    let clean_sup = superseded_by.trim();
    let targets: BTreeSet<String> = ids
        .iter()
        .map(|s| s.trim().strip_prefix("m:").unwrap_or(s.trim()).to_owned())
        .filter(|s| !s.is_empty() && s != clean_sup)
        .collect();
    if targets.is_empty() {
        return Ok(0);
    }
    let now = model::now();
    mutate_active_entries_batch(root, |entry| {
        if !targets.contains(&entry.id) {
            return false;
        }
        if entry
            .invalidated_at
            .as_deref()
            .is_none_or(|s| s.trim().is_empty())
        {
            entry.invalidated_at = Some(now.clone());
        }
        if !clean_sup.is_empty() {
            entry.superseded_by = Some(clean_sup.to_owned());
        }
        entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
        true
    })
}

/// Settle task outcome feedback across exposed and expanded memory entries and capsule skills
/// in a single locked batch pass:
/// - Expanded memories receive `polarity.delta()` utility adjustment and reset unexpanded streak (`exposures = 0`).
/// - Unexpanded memories that appeared in `[Loop Memory Index]` increment `exposures` so chronically
///   ignored items automatically decay in ranking.
pub fn settle_task_memory_feedback(
    memory_root: &Path,
    capsules_root: &Path,
    capsule_id: Option<&str>,
    exposed_memory_ids: &[String],
    expanded_memory_ids: &[String],
    expanded_skill_ids: &[String],
    polarity: OutcomePolarity,
) -> Result<()> {
    let expanded_set: BTreeSet<String> = expanded_memory_ids
        .iter()
        .map(|s| s.trim().strip_prefix("m:").unwrap_or(s.trim()).to_owned())
        .filter(|s| !s.is_empty())
        .collect();
    let unexpanded_exposed_set: BTreeSet<String> = exposed_memory_ids
        .iter()
        .map(|s| s.trim().strip_prefix("m:").unwrap_or(s.trim()).to_owned())
        .filter(|s| !s.is_empty() && !expanded_set.contains(s))
        .collect();
    let delta = polarity.delta();

    if !expanded_set.is_empty() || !unexpanded_exposed_set.is_empty() {
        let _ = mutate_active_entries_batch(memory_root, |entry| {
            if expanded_set.contains(&entry.id) {
                entry.exposures = 0;
                if entry.expansions == 0 {
                    entry.expansions = 1;
                }
                if delta != 0 {
                    entry.utility = (entry.utility + delta).clamp(-10, 50);
                    entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
                }
                true
            } else if unexpanded_exposed_set.contains(&entry.id) {
                // Passive unexpanded exposure counting must not advance `updated_at`,
                // ensuring peer soft-invalidations or tombstones always win in LWW merges.
                entry.exposures = entry.exposures.saturating_add(1);
                true
            } else {
                false
            }
        });
    }

    if delta != 0
        && let Some(cap_id) = capsule_id.filter(|c| !c.trim().is_empty() && *c != "none")
        && !expanded_skill_ids.is_empty()
    {
        let clean_skills: Vec<String> = expanded_skill_ids
            .iter()
            .map(|s| s.trim().strip_prefix("s:").unwrap_or(s.trim()).to_owned())
            .filter(|s| !s.is_empty())
            .collect();
        let _ = crate::engine::capsules::settle_skill_outcomes(
            capsules_root,
            cap_id,
            &clean_skills,
            delta,
        );
    }
    Ok(())
}

/// Compose a prompt with `[Loop Shared Memory]`, `[Live Repo Facts (FACTS.md)]`, and
/// `[Loop Runtime Capabilities]` injected before `[User Task]`.
pub fn inject_memory_into_prompt_with_workspace(
    root: &Path,
    project: Option<&str>,
    workspace: Option<&Path>,
    prompt: &str,
    max_chars: usize,
) -> String {
    inject_memory_into_prompt_with_workspace_and_provider(
        root, project, workspace, prompt, max_chars, None,
    )
}

pub fn inject_memory_into_prompt_with_workspace_and_provider(
    root: &Path,
    project: Option<&str>,
    workspace: Option<&Path>,
    prompt: &str,
    max_chars: usize,
    provider: Option<&str>,
) -> String {
    let lead = prompt.trim_start();
    if lead.starts_with(GLOBAL_IRON_RULES_HEADER)
        || lead.starts_with("[Loop Global Iron Rules")
        || lead.starts_with("[Loop Shared Memory")
        || lead.starts_with(MEMORY_INDEX_HEADER_PREFIX)
        || lead.starts_with(ACTIVE_MEMORY_CAPSULE_PREFIX)
        || lead.starts_with(LIVE_REPO_FACTS_HEADER)
        || lead.starts_with(WORKSPACE_LAYOUT_HEADER)
        || lead.starts_with("[Loop Runtime Capabilities]")
    {
        return prompt.to_owned();
    }
    let memory_block = render_prompt_context(root, project, prompt, max_chars);
    let facts_block = workspace.and_then(render_live_repo_facts_block);
    let layout_block = workspace.and_then(render_workspace_layout_block);
    if memory_block.is_none() && facts_block.is_none() && layout_block.is_none() {
        return prompt.to_owned();
    }
    let capabilities_block = runtime_capabilities_block_for_provider(provider);
    let mut sections: Vec<String> = Vec::with_capacity(5);
    if let Some(mem) = memory_block {
        sections.push(mem);
    }
    if let Some(facts) = facts_block {
        sections.push(facts);
    }
    if let Some(layout) = layout_block {
        sections.push(layout);
    }
    sections.push(capabilities_block.to_owned());
    sections.push(format!("[User Task]\n{prompt}"));
    sections.join("\n\n")
}

pub fn with_runtime_capabilities(prompt: &str) -> String {
    with_runtime_capabilities_for_workspace(prompt, None)
}

pub fn with_runtime_capabilities_for_workspace(prompt: &str, workspace: Option<&Path>) -> String {
    with_runtime_capabilities_for_provider(prompt, workspace, None)
}

fn join_optional_repo_blocks(facts: Option<String>, layout: Option<String>) -> Option<String> {
    match (facts, layout) {
        (Some(f), Some(l)) => Some(format!("{f}\n\n{l}")),
        (Some(f), None) => Some(f),
        (None, Some(l)) => Some(l),
        (None, None) => None,
    }
}

pub fn with_runtime_capabilities_for_provider(
    prompt: &str,
    workspace: Option<&Path>,
    provider: Option<&str>,
) -> String {
    let capabilities_block = runtime_capabilities_block_for_provider(provider);
    let lead = prompt.trim_start();
    let has_facts = lead.starts_with(LIVE_REPO_FACTS_HEADER)
        || find_standalone_line_marker(prompt, LIVE_REPO_FACTS_HEADER, 0).is_some();
    let has_layout = lead.starts_with(WORKSPACE_LAYOUT_HEADER)
        || find_standalone_line_marker(prompt, WORKSPACE_LAYOUT_HEADER, 0).is_some();
    let facts_block = if has_facts {
        None
    } else {
        workspace.and_then(render_live_repo_facts_block)
    };
    let layout_block = if has_layout {
        None
    } else {
        workspace.and_then(render_workspace_layout_block)
    };
    let repo_blocks = join_optional_repo_blocks(facts_block, layout_block);

    if lead.starts_with("[Loop Runtime Capabilities]")
        || find_standalone_line_marker(prompt, "[Loop Runtime Capabilities]", 0).is_some()
    {
        if let Some(extra) = repo_blocks
            && let Some((cap_start, _)) =
                find_standalone_line_marker(prompt, "[Loop Runtime Capabilities]", 0)
        {
            let head = prompt[..cap_start].trim_end();
            let tail = &prompt[cap_start..];
            return if head.is_empty() {
                format!("{extra}\n\n{tail}")
            } else {
                format!("{head}\n\n{extra}\n\n{tail}")
            };
        }
        return prompt.to_owned();
    }

    if (lead.starts_with("[Loop Shared Memory")
        || lead.starts_with(MEMORY_INDEX_HEADER_PREFIX)
        || lead.starts_with(ACTIVE_MEMORY_CAPSULE_PREFIX)
        || lead.starts_with(LIVE_REPO_FACTS_HEADER)
        || lead.starts_with(WORKSPACE_LAYOUT_HEADER))
        && let Some((line_start, _)) = find_standalone_line_marker(prompt, "[User Task]", 0)
    {
        let head = prompt[..line_start].trim_end();
        let tail = &prompt[line_start..];
        return match repo_blocks {
            Some(extra) => format!("{head}\n\n{extra}\n\n{capabilities_block}\n\n{tail}"),
            None => format!("{head}\n\n{capabilities_block}\n\n{tail}"),
        };
    }

    match repo_blocks {
        Some(extra) => format!("{extra}\n\n{capabilities_block}\n\n[User Task]\n{prompt}"),
        None => format!("{capabilities_block}\n\n[User Task]\n{prompt}"),
    }
}

fn find_standalone_line_marker(
    text: &str,
    marker: &str,
    start_at: usize,
) -> Option<(usize, usize)> {
    let mut offset = start_at.min(text.len());
    while offset < text.len() {
        let (line_end, next_offset) = match text[offset..].find('\n') {
            Some(rel) => (offset + rel, offset + rel + 1),
            None => (text.len(), text.len()),
        };
        if text[offset..line_end].trim() == marker {
            return Some((offset, next_offset));
        }
        offset = next_offset;
    }
    None
}

fn rfind_standalone_line_marker(text: &str, marker: &str) -> Option<(usize, usize)> {
    let mut found = None;
    let mut search_from = 0;
    while let Some((start, end)) = find_standalone_line_marker(text, marker, search_from) {
        found = Some((start, end));
        if end <= search_from || end >= text.len() {
            break;
        }
        search_from = end;
    }
    found
}

/// Conflict-free bidirectional LWW merge of two memory Markdown files (`p620` / `imac` / `air`).
pub fn merge_markdown_documents(
    local_md: &str,
    remote_md: &str,
    project: &str,
    bucket: &str,
) -> String {
    let (local_pre, local_entries) = parse_markdown_document(local_md, project, bucket);
    let (remote_pre, remote_entries) = parse_markdown_document(remote_md, project, bucket);

    let mut by_id: BTreeMap<String, MemoryEntry> = BTreeMap::new();
    for entry in local_entries.into_iter().chain(remote_entries.into_iter()) {
        by_id
            .entry(entry.id.clone())
            .and_modify(|existing| {
                if compare_entry_lww(&entry, existing).is_gt() {
                    *existing = entry.clone();
                }
            })
            .or_insert(entry);
    }

    let mut merged: Vec<MemoryEntry> = by_id.into_values().collect();
    merged.sort_by(|a, b| a.timestamp.cmp(&b.timestamp).then_with(|| a.id.cmp(&b.id)));

    let preamble = match local_pre.trim().len().cmp(&remote_pre.trim().len()) {
        std::cmp::Ordering::Greater => local_pre,
        std::cmp::Ordering::Less => remote_pre,
        std::cmp::Ordering::Equal => {
            if !local_pre.trim().is_empty() && local_pre >= remote_pre {
                local_pre
            } else if !remote_pre.trim().is_empty() {
                remote_pre
            } else {
                default_header(project, bucket, false)
            }
        }
    };

    format_markdown_document(&preamble, &merged)
}

fn is_safe_rel_markdown_path(rel: &str) -> bool {
    if rel.is_empty()
        || !rel.ends_with(".md")
        || rel.starts_with('/')
        || rel.contains('\\')
        || rel.contains("..")
        || rel.contains('\0')
    {
        return false;
    }
    Path::new(rel).components().all(|c| match c {
        Component::Normal(seg) => {
            let s = seg.to_string_lossy();
            !s.is_empty() && !s.starts_with('.')
        }
        _ => false,
    })
}

/// Atomically merge an incoming `{ "rel/path.md": "content" }` snapshot into `root` while holding
/// an exclusive `flock` on `<root>/.sync.lock`, returning the complete merged Markdown map.
pub fn merge_markdown_map_locked(
    root: &Path,
    incoming: &BTreeMap<String, String>,
) -> Result<BTreeMap<String, String>> {
    let _lock = acquire_sync_lock(root)?;
    let mut disk_map = collect_local_markdown(root);

    let mut all_paths: BTreeSet<String> = BTreeSet::new();
    all_paths.extend(disk_map.keys().cloned());
    for rel in incoming.keys() {
        if is_safe_rel_markdown_path(rel) {
            all_paths.insert(rel.clone());
        }
    }

    let mut merged_map = BTreeMap::new();
    for rel in all_paths {
        if !is_safe_rel_markdown_path(&rel) {
            continue;
        }
        let disk_raw = disk_map.remove(&rel).unwrap_or_default();
        let inc_raw = incoming.get(&rel).map(String::as_str).unwrap_or("");
        let (project, bucket) = infer_project_bucket_from_rel(&rel);
        let merged = merge_markdown_documents(&disk_raw, inc_raw, &project, &bucket);
        write_atomic(&root.join(&rel), &merged)?;
        merged_map.insert(rel, merged);
    }

    Ok(merged_map)
}

const CAPSULE_SYNC_PREFIX: &str = "__capsules__/";
const CAPSULE_SYNC_MANIFEST_KEY: &str = "__capsules__/.manifest";
const ROUTING_POLICY_SYNC_KEY: &str = "__routing_policy__/routing-policy.json";

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct CapsuleSyncManifest {
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    tombstones: BTreeMap<String, String>,
}

fn encode_capsule_sync_manifest(tombstones: &BTreeMap<String, String>) -> String {
    let manifest = CapsuleSyncManifest {
        tombstones: tombstones.clone(),
    };
    serde_json::to_string(&manifest).unwrap_or_else(|_| "{}".to_owned())
}

fn decode_capsule_sync_manifest(raw: &str) -> BTreeMap<String, String> {
    serde_json::from_str::<CapsuleSyncManifest>(raw)
        .map(|m| m.tombstones)
        .unwrap_or_default()
}

fn normalize_capsule_ledger_sync_filename(ledger_name: &str) -> Result<String> {
    let trimmed = ledger_name.trim();
    if trimmed.is_empty() {
        return Err("CAPSULE_LEDGER_FILENAME_INVALID:empty".into());
    }
    let lowered = trimmed.to_ascii_lowercase();
    let candidate = if lowered.ends_with(".json") {
        lowered
    } else {
        format!("{lowered}.json")
    };
    if !crate::engine::capsules::is_safe_capsule_filename(&candidate) {
        return Err(format!("CAPSULE_LEDGER_FILENAME_INVALID:{ledger_name}"));
    }
    let stem = candidate.trim_end_matches(".json");
    let slug = crate::engine::capsules::sanitize_capsule_slug(stem);
    if slug.is_empty() || slug == "none" || slug == "auto" {
        return Err(format!("CAPSULE_LEDGER_ID_INVALID:{ledger_name}"));
    }
    Ok(format!("{slug}.json"))
}

fn insert_incoming_ledger_lww(
    target: &mut BTreeMap<String, String>,
    canonical_name: String,
    raw: String,
) -> Result<()> {
    if let Some(existing_raw) = target.get(&canonical_name) {
        let existing_ledger =
            serde_json::from_str::<crate::engine::capsules::CapsuleLedger>(existing_raw)
                .map_err(|e| format!("CAPSULE_LEDGER_DECODE:{canonical_name}:{e}"))?;
        let incoming_ledger = serde_json::from_str::<crate::engine::capsules::CapsuleLedger>(&raw)
            .map_err(|e| format!("CAPSULE_LEDGER_DECODE:{canonical_name}:{e}"))?;
        let should_replace =
            match compare_timestamps(&incoming_ledger.updated_at, &existing_ledger.updated_at) {
                std::cmp::Ordering::Greater => true,
                std::cmp::Ordering::Less => false,
                std::cmp::Ordering::Equal => raw > *existing_raw,
            };
        if !should_replace {
            return Ok(());
        }
    }
    target.insert(canonical_name, raw);
    Ok(())
}

/// Execute `memory-merge-stdin` semantics: decode JSON map from `stdin_raw`, atomically merge
/// under `<root>/.sync.lock`, and encode the complete merged map as JSON.
/// When `__capsules__/` keys are present, also bidirectionally merges sibling `capsules/*.json`
/// and LWW deletion tombstones via `__capsules__/.manifest`, while preserving full backwards
/// compatibility with legacy `.md`-only and `{}`-manifest callers.
pub fn merge_markdown_stdin_json(root: &Path, stdin_raw: &str) -> Result<String> {
    let trimmed = stdin_raw.trim();
    let incoming: BTreeMap<String, String> = if trimmed.is_empty() {
        BTreeMap::new()
    } else {
        serde_json::from_str(trimmed).map_err(|e| format!("MEMORY_MERGE_STDIN_DECODE:{e}"))?
    };

    let mut incoming_md = BTreeMap::new();
    let mut incoming_caps = BTreeMap::new();
    let mut incoming_ledgers = BTreeMap::new();
    let mut incoming_tombstones = BTreeMap::new();
    let mut incoming_routing_policy: Option<String> = None;
    let mut wants_capsules = false;
    let mut wants_ledgers = false;
    for (key, value) in incoming {
        if key == ROUTING_POLICY_SYNC_KEY {
            incoming_routing_policy = Some(value);
        } else if let Some(ledger_name) = key.strip_prefix("__capsule_ledger__/") {
            wants_ledgers = true;
            let canonical_name = normalize_capsule_ledger_sync_filename(ledger_name)?;
            insert_incoming_ledger_lww(&mut incoming_ledgers, canonical_name, value)?;
        } else if let Some(cap_name) = key.strip_prefix(CAPSULE_SYNC_PREFIX) {
            wants_capsules = true;
            if cap_name == ".manifest" {
                incoming_tombstones = decode_capsule_sync_manifest(&value);
            } else if crate::engine::capsules::is_safe_capsule_filename(cap_name) {
                incoming_caps.insert(cap_name.to_owned(), value);
            }
        } else {
            incoming_md.insert(key, value);
        }
    }

    let mut merged = merge_markdown_map_locked(root, &incoming_md)?;
    if wants_capsules {
        let cap_root = crate::engine::capsules::capsules_root_for_memory_root(root);
        let (merged_caps, merged_tombstones) =
            crate::engine::capsules::merge_capsule_map_with_tombstones_locked(
                &cap_root,
                &incoming_caps,
                &incoming_tombstones,
            )?;
        merged.insert(
            CAPSULE_SYNC_MANIFEST_KEY.to_owned(),
            encode_capsule_sync_manifest(&merged_tombstones),
        );
        for (name, content) in merged_caps {
            merged.insert(format!("{CAPSULE_SYNC_PREFIX}{name}"), content);
        }
    }
    if wants_capsules || wants_ledgers {
        let cap_root = crate::engine::capsules::capsules_root_for_memory_root(root);
        let merged_ledgers =
            crate::engine::capsules::merge_capsule_ledger_map_locked(&cap_root, &incoming_ledgers)?;
        for (name, content) in merged_ledgers {
            merged.insert(format!("__capsule_ledger__/{name}"), content);
        }
    }
    if let Some(ref raw_policy) = incoming_routing_policy {
        let policy_dir = crate::engine::routing_policy::policy_dir_for_memory_root(root);
        if let Ok(Some(merged_policy)) =
            crate::engine::routing_policy::merge_policy_lww_in_dir(&policy_dir, raw_policy)
        {
            merged.insert(ROUTING_POLICY_SYNC_KEY.to_owned(), merged_policy);
        }
    }
    serde_json::to_string(&merged).map_err(|e| format!("MEMORY_MERGE_STDIN_ENCODE:{e}"))
}

const DISTILL_TASK_COMPLETION_SYSTEM_PROMPT: &str = "You distill completed engineering or quant research tasks into cross-host memory (V2 progressive disclosure + dual-tier lifecycle + bi-temporal invalidation).\n\
Return ONLY a JSON array of 0 to 3 items. Each item MUST have:\n\
{\"bucket\": \"decisions\"|\"research\", \"scope\": \"project\"|\"global\", \"tier\": \"durable\"|\"episodic\", \"summary\": \"极简索引标题（<= 42字）\", \"text\": \"完整高密度事实结论（<= 160字）\", \"paths\": [\"可选关联相对路径或glob\"], \"supersedes_ids\": [\"被本条新结论推翻或替代的旧记忆id\"]}\n\
Rules:\n\
- Language & Style: ALWAYS write `summary` (<= 42 chars) and `text` (<= 160 chars) in concise Simplified Chinese (简体中文), zero filler. Keep exact English file paths, CLI commands, symbol/function/field names, error codes, and concrete numbers verbatim.\n\
- Dual-Tier Lifecycle (`tier`): Set `\"tier\": \"durable\"` ONLY for long-lived architectural constraints, verified engineering decisions, reusable contracts/laws, 0-ULP invariants, unfixed P2 guardrails, canonical data/file/service paths, or `[FALSIFIED]` dead-end hypotheses. Set `\"tier\": \"episodic\"` (7-day TTL) for phase/stage-gate verdicts (`HOLD`/`NO_GO`/`MARGINAL`/`READY_FOR_*`), single-run ablation numbers, or round-specific progress checkpoints.\n\
- Path Scoping (`paths`): When a takeaway applies to specific modules/files (e.g. `[\"kernel/src/engine/store.rs\"]`, `[\"MonitorApp/**\"]`), populate `paths` (1-4 repo-relative globs); leave `[]` for repo-wide rules.\n\
- Bi-Temporal Invalidation (`supersedes_ids`): Compare against `[Existing Active Project Memories]`. If this task replaces, fixes, upgrades, or falsifies any listed memory, include its exact `id` in `supersedes_ids` so stale facts leave the active index.\n\
- EXPLICITLY SKIP transient point-in-time snapshots or anything directly readable from `FACTS.md` or `git log`: one-off version lag or stale binary/build drift, temporary workspace/runtime state drift, pending-verification items (待核对现状), single-incident transient race/error/log snapshots, or routine status/git/smoke checks. Return [] when nothing worth retaining was learned.\n\
- Default to \"scope\": \"project\". Never put repo/file/service/experiment-specific findings into \"global\".\n\
- Output valid JSON array only.";

pub(crate) fn apply_distilled_items(
    root: &Path,
    resolved_project: Option<&str>,
    fallback_project: Option<&str>,
    host_label: &str,
    task_ref: &str,
    items: Vec<DistilledItem>,
) -> Vec<MemoryEntry> {
    let mut written = Vec::new();
    for item in items.into_iter().take(3) {
        let target_proj = resolved_project.or_else(|| {
            if item.scope == "global" {
                None
            } else {
                fallback_project
            }
        });
        if let Ok(entry) = append_entry_with_tier(
            root,
            target_proj,
            &item.bucket,
            host_label,
            Some(task_ref),
            &item.text,
            item.summary.as_deref(),
            item.paths,
            item.tier.as_deref(),
        ) {
            if !item.supersedes_ids.is_empty() {
                let valid_old: Vec<String> = item
                    .supersedes_ids
                    .into_iter()
                    .filter(|old_id| old_id.trim() != entry.id)
                    .collect();
                let _ = invalidate_entries_by_id(root, &valid_old, &entry.id);
            }
            written.push(entry);
        }
    }
    written
}

/// Convenience wrapper for tests and deterministic callers where project is already resolved.
#[cfg(test)]
pub(crate) fn apply_distilled_items_for_test(
    root: &Path,
    project: Option<&str>,
    host_label: &str,
    task_ref: &str,
    items: Vec<DistilledItem>,
) -> Vec<MemoryEntry> {
    apply_distilled_items(root, project, project, host_label, task_ref, items)
}

/// Distill 0–3 durable takeaways from a completed task using System 2 (OpenCode Go DeepSeek Flash).
/// Spends zero AGY quota, auto-extracts L1 `summary` + `paths`, and bi-temporally invalidates
/// superseded entries in place.
pub fn distill_task_completion(
    config: &SupervisorConfig,
    root: &Path,
    host: &str,
    project: Option<&str>,
    task_ref: &str,
    prompt: &str,
    result_text: &str,
) -> Result<Vec<MemoryEntry>> {
    let trimmed_result = result_text.trim();
    if trimmed_result.chars().count() < 80 {
        return Ok(Vec::new());
    }
    let Some(api_key) = config
        .opencode_go_api_key
        .as_deref()
        .filter(|k| !k.is_empty())
    else {
        return Ok(Vec::new());
    };

    let host_label = if host.trim().is_empty() {
        detect_host_label()
    } else {
        normalize_host_label(host).unwrap_or_else(|| host.trim().to_owned())
    };
    let client =
        OpenCodeGoClient::new(api_key.to_owned()).with_model(config.opencode_model.clone());
    let proj_label = project.unwrap_or("global");
    let clean_prompt = strip_injected_memory_prefix(prompt);
    let sys = DISTILL_TASK_COMPLETION_SYSTEM_PROMPT;

    let resolved_project = project
        .map(str::trim)
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"));
    let existing_active = if let Some(proj) = resolved_project {
        read_whitelist_entries(root, &[proj.to_owned()], Some(proj), Some(clean_prompt), 32)
    } else {
        Vec::new()
    };
    let existing_block = if existing_active.is_empty() {
        "(none)".to_owned()
    } else {
        existing_active
            .iter()
            .map(|e| {
                let day = e
                    .effective_updated_at()
                    .get(..10)
                    .or_else(|| e.timestamp.get(..10))
                    .unwrap_or("unknown");
                let preview: String = e.text.chars().take(96).collect();
                format!(
                    "- id={} [{} | {} | {}] {} | {}",
                    e.id,
                    day,
                    e.bucket,
                    e.effective_tier(),
                    e.effective_summary(),
                    preview
                )
            })
            .collect::<Vec<_>>()
            .join("\n")
    };

    let user = format!(
        "host: {host_label}\nproject: {proj_label}\ntask_ref: {task_ref}\n\n[Existing Active Project Memories]\n{existing_block}\n\n[Prompt]\n{}\n\n[Result]\n{}",
        clean_prompt.chars().take(1200).collect::<String>(),
        trimmed_result.chars().take(3600).collect::<String>()
    );

    let session_id = format!("loop-mem-distill-{task_ref}");
    let completion = client.chat(
        &session_id,
        &[ChatMessage::system(sys), ChatMessage::user(user)],
        &[],
        Some(1536),
    )?;
    let raw = completion.content.unwrap_or_default();
    let extracted = parse_distilled_items(&raw);

    Ok(apply_distilled_items(
        root,
        resolved_project,
        project,
        &host_label,
        task_ref,
        extracted,
    ))
}

// MARK: - L2 Memory Consolidation (DeepSeek Flash, Zero AGY Cost)

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ConsolidateOptions {
    pub memory_root: PathBuf,
    pub project: Option<String>,
    pub host: String,
    pub dry_run: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConsolidateAction {
    pub kind: String,
    pub target_project: String,
    pub bucket: String,
    pub text: String,
    pub replaces_ids: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConsolidateReport {
    pub scope: String,
    pub dry_run: bool,
    pub scanned_entries: usize,
    pub remaining_entries: usize,
    pub merged_count: usize,
    pub archived_count: usize,
    pub demoted_to_project: usize,
    pub promoted_to_global: usize,
    #[serde(default)]
    pub skills_updated: usize,
    #[serde(default)]
    pub skills_pruned: usize,
    pub summary: String,
    pub actions: Vec<ConsolidateAction>,
}

fn deserialize_null_default<'de, D, T>(deserializer: D) -> std::result::Result<T, D::Error>
where
    T: Default + Deserialize<'de>,
    D: serde::Deserializer<'de>,
{
    let opt = Option::deserialize(deserializer)?;
    Ok(opt.unwrap_or_default())
}

#[derive(Clone, Debug, Default, Deserialize)]
struct ConsolidationPlan {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    archive_ids: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    demote: Vec<ConsolidationDemote>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    merge: Vec<ConsolidationMerge>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    promote_to_global: Vec<ConsolidationMerge>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    summary: String,
}

#[derive(Clone, Debug, Deserialize)]
struct ConsolidationDemote {
    id: String,
    target_project: String,
    #[serde(default)]
    bucket: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
struct ConsolidationMerge {
    #[serde(
        default = "default_decisions_bucket",
        deserialize_with = "deserialize_null_default"
    )]
    bucket: String,
    text: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    replaces_ids: Vec<String>,
}

fn default_decisions_bucket() -> String {
    "decisions".to_owned()
}

fn parse_consolidation_plan(raw: &str) -> ConsolidationPlan {
    let trimmed = raw.trim();
    let unwrapped = if let Some(rest) = trimmed.strip_prefix("```") {
        let body = rest
            .strip_prefix("json")
            .or_else(|| rest.strip_prefix("JSON"))
            .unwrap_or(rest)
            .trim_start_matches(['\r', '\n']);
        body.strip_suffix("```").unwrap_or(body).trim()
    } else {
        trimmed
    };
    if let Ok(plan) = serde_json::from_str::<ConsolidationPlan>(unwrapped) {
        return plan;
    }
    if let (Some(start), Some(end)) = (unwrapped.find('{'), unwrapped.rfind('}'))
        && start < end
        && let Ok(plan) = serde_json::from_str::<ConsolidationPlan>(&unwrapped[start..=end])
    {
        return plan;
    }
    ConsolidationPlan::default()
}

const CONSOLIDATE_GLOBAL_SYSTEM_PROMPT: &str = "You consolidate Loop's `global` cross-project Iron Rules memory pool.\n\
    `global` MUST stay ultra-compact (<= 1000 chars total, ~5-10 cross-project iron rules only: host topology, model routing, unified loop-job/loop-exp spine, universal coding/UI rules).\n\
    Any entry mentioning a specific repository, file path, service unit, strategy/symbol, or project bug MUST be demoted to its concrete project.\n\
    Return ONLY a valid JSON object:\n\
    {\"demote\": [{\"id\": \"...\", \"target_project\": \"loop|orion-hft|orion-microfm|orion-research|...\", \"bucket\": \"decisions|research\"}], \"merge\": [{\"bucket\": \"decisions|research\", \"text\": \"极简简体中文铁律（<= 100字）\", \"replaces_ids\": [\"id1\", \"id2\"]}], \"archive_ids\": [\"obsolete_id\"], \"summary\": \"一句简短中文总结\"}\n\
    Rules:\n\
    - Language & Style: ALWAYS write `merge[].text` in concise Simplified Chinese (简体中文, <= 100 chars), preserving exact English paths, CLI commands, symbol names, and numbers verbatim. Every entry currently written mostly in English MUST be rewritten into concise Simplified Chinese via `merge` (using `replaces_ids: [id]` even for a single entry).\n\
    - Only reference IDs that appear verbatim in the input.\n\
    - Prefer known project names when demoting (e.g. `loop`, `orion-hft`, `orion-microfm`, `orion-research`, `orion-mkt-recorder`).\n\
    - Never invent facts or lose concrete numbers/paths when merging.\n\
    - Output valid JSON only.";

pub const CONSOLIDATE_PROJECT_SYSTEM_PROMPT: &str = "You consolidate a project's active Loop memory pool to remove bloat, merge fragmented findings, and archive superseded or reality-contradicted entries.\n\
    Goal: keep active entries crisp, high-signal, reality-grounded, non-overlapping, and written in concise Simplified Chinese (ideally <= 25 entries, <= 3200 chars).\n\
    Return ONLY a valid JSON object:\n\
    {\"merge\": [{\"bucket\": \"decisions|research\", \"text\": \"极简简体中文结论（<= 100字）\", \"replaces_ids\": [\"id1\", \"id2\"]}], \"archive_ids\": [\"superseded_or_duplicate_id\"], \"promote_to_global\": [{\"bucket\": \"decisions\", \"text\": \"极简简体中文跨项目铁律（<= 90字）\", \"replaces_ids\": [\"id\"]}], \"summary\": \"一句简短中文总结\"}\n\
    Rules:\n\
    - Language & Style: ALWAYS write `merge[].text` and `promote_to_global[].text` in concise Simplified Chinese (简体中文, <= 100 chars), preserving exact English file paths, CLI commands, symbol/field names, error codes, and concrete numbers verbatim. MANDATORY: EVERY entry whose prose is in English (even if short, already concise, or standalone) MUST be rewritten into concise Simplified Chinese via `merge` (using `replaces_ids: [id]` for single-entry translation) or merged with related entries. Do NOT skip English entries.\n\
    - Reality Alignment (HARD RULE): Cross-check every active entry against `[Project Reality Anchor]` (`FACTS.md` and recent `git log -n 20 --oneline`) whenever provided. Any entry that has already been fixed/resolved by recent commits, superseded or contradicted by `FACTS.md`, or describes a one-off transient fault, stale binary/build lag, or version drift MUST be added directly to `archive_ids` for tombstone eviction instead of being kept or rewritten.\n\
    - Stale Research Soft-Decay (HARD RULE): Any entry tagged `stale_research=true` (older than 14 days in `research`) MUST be preferentially added to `archive_ids` for tombstone eviction, UNLESS it represents a durable long-term core law worth promoting/merging into `decisions` (`[FALSIFIED]` dead-end entries are never tagged stale and must be preserved).\n\
    - Only reference IDs that appear verbatim in the input.\n\
    - Only use `promote_to_global` for rare universal cross-project rules with ZERO repo/file/strategy specifics (usually []).\n\
    - When newer entries supersede older ones on the same topic, archive the older IDs or merge them into one crisp current truth.\n\
    - Never drop verified metrics, file paths, or hard constraints when merging.\n\
    - Output valid JSON only.";

fn load_known_workspaces_read_only(
    memory_root: &Path,
) -> Vec<workspace_memory::WorkspaceMemoryRow> {
    let mut candidates = Vec::new();
    if let Some(parent) = memory_root.parent().filter(|p| !p.as_os_str().is_empty()) {
        candidates.push(parent.join("engine.sqlite3"));
    }
    let default_db = default_engine_db_path();
    if !candidates.iter().any(|p| p == &default_db) {
        candidates.push(default_db);
    }
    let flags =
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
    for db_path in candidates {
        if !db_path.is_file() {
            continue;
        }
        let Ok(conn) = rusqlite::Connection::open_with_flags(&db_path, flags) else {
            continue;
        };
        let _ = conn.busy_timeout(std::time::Duration::from_secs(2));
        let Ok(mut stmt) = conn.prepare(
            "SELECT workspace, name, git_remote, summary, keywords, use_count, \
                    last_used_at, discovered_at, updated_at \
             FROM workspace_memory \
             ORDER BY use_count DESC, last_used_at DESC, updated_at DESC \
             LIMIT 100",
        ) else {
            continue;
        };
        let Ok(rows) = stmt.query_map([], |row| {
            Ok(workspace_memory::WorkspaceMemoryRow {
                workspace: row.get(0)?,
                name: row.get(1)?,
                git_remote: row.get(2)?,
                summary: row.get(3)?,
                keywords: row.get(4)?,
                use_count: row.get(5)?,
                last_used_at: row.get(6)?,
                discovered_at: row.get(7)?,
                updated_at: row.get(8)?,
            })
        }) else {
            continue;
        };
        let collected: Vec<_> = rows.filter_map(|r| r.ok()).collect();
        if !collected.is_empty() {
            return collected;
        }
    }
    Vec::new()
}

fn resolve_project_git_root(
    project: &str,
    known_workspaces: &[workspace_memory::WorkspaceMemoryRow],
    scan_roots: &[PathBuf],
) -> Option<PathBuf> {
    let trimmed = project.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("global") {
        return None;
    }
    let sanitized = sanitize_project(trimmed);

    let as_path = Path::new(trimmed);
    if as_path.is_absolute() && as_path.is_dir() {
        return workspace_memory::enclosing_git_root(as_path);
    }

    for row in known_workspaces {
        if row.name.eq_ignore_ascii_case(trimmed)
            || sanitize_project(&row.name).eq_ignore_ascii_case(&sanitized)
        {
            let p = PathBuf::from(&row.workspace);
            if p.is_dir()
                && let Some(git_root) = workspace_memory::enclosing_git_root(&p)
            {
                return Some(git_root);
            }
        }
    }

    for root in scan_roots {
        let direct = root.join(trimmed);
        if direct.is_dir() && direct.join(".git").exists() {
            return Some(direct);
        }
        if let Ok(entries) = fs::read_dir(root) {
            for entry in entries.flatten() {
                let p = entry.path();
                if p.is_dir()
                    && p.join(".git").exists()
                    && p.file_name().and_then(|n| n.to_str()).is_some_and(|n| {
                        n.eq_ignore_ascii_case(trimmed)
                            || sanitize_project(n).eq_ignore_ascii_case(&sanitized)
                    })
                {
                    return Some(p);
                }
            }
        }
    }

    None
}

fn read_recent_git_log_oneline(repo_root: &Path, limit: usize) -> Option<Vec<String>> {
    if limit == 0 || !repo_root.is_dir() {
        return None;
    }
    let output = Command::new("git")
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .arg("-C")
        .arg(repo_root)
        .args(["log", "-n", &limit.to_string(), "--oneline"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let commits: Vec<String> = String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(|line| {
            if line.chars().count() > 160 {
                line.chars().take(160).collect()
            } else {
                line.to_owned()
            }
        })
        .take(limit)
        .collect();
    (!commits.is_empty()).then_some(commits)
}

fn collect_project_reality_context_from_repo(repo_path: &Path) -> Option<String> {
    if !repo_path.is_dir() {
        return None;
    }
    let git_root = workspace_memory::enclosing_git_root(repo_path)?;
    let facts = crate::engine::repo_steward::read_live_repo_facts(&git_root).and_then(|raw| {
        crate::engine::repo_steward::clamp_facts_for_prompt(
            &raw,
            60,
            MAX_CONSOLIDATE_REALITY_FACTS_CHARS,
        )
    });
    let commits = read_recent_git_log_oneline(&git_root, MAX_CONSOLIDATE_REALITY_GIT_COMMITS);
    if facts.is_none() && commits.is_none() {
        return None;
    }

    let mut sections = Vec::new();
    sections.push(format!("repo_root: {}", git_root.display()));
    if let Some(facts_text) = facts {
        sections.push(format!("[FACTS.md]\n{facts_text}"));
    }
    if let Some(commit_lines) = commits {
        let joined = commit_lines
            .into_iter()
            .map(|c| format!("- {c}"))
            .collect::<Vec<_>>()
            .join("\n");
        sections.push(format!(
            "[Recent Git Log (-n {MAX_CONSOLIDATE_REALITY_GIT_COMMITS})]\n{joined}"
        ));
    }
    Some(sections.join("\n"))
}

/// Collect a read-only reality anchor (`FACTS.md` <= 3600 chars + `git log -n 20 --oneline`) for a
/// non-`global` project scope during L2 consolidation. Silently returns `None` when the scope is
/// `global`, no matching local repository exists, or the directory is not a git repository.
pub fn collect_project_reality_context(memory_root: &Path, project: &str) -> Option<String> {
    let trimmed = project.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("global") {
        return None;
    }
    let known_workspaces = load_known_workspaces_read_only(memory_root);
    let scan_roots = workspace_memory::default_scan_roots();
    let repo_root = resolve_project_git_root(trimmed, &known_workspaces, &scan_roots)?;
    collect_project_reality_context_from_repo(&repo_root)
}

fn is_stale_research_entry(entry: &MemoryEntry, now: DateTime<Utc>) -> bool {
    if entry.bucket != "research" {
        return false;
    }
    if entry.text.to_ascii_uppercase().contains("[FALSIFIED]") {
        return false;
    }
    let Ok(updated) = DateTime::parse_from_rfc3339(entry.effective_updated_at()) else {
        return false;
    };
    now.signed_duration_since(updated.with_timezone(&Utc))
        > ChronoDuration::days(STALE_RESEARCH_DAYS)
}

fn format_consolidation_entry_line(entry: &MemoryEntry, now: DateTime<Utc>) -> String {
    let day = entry.timestamp.get(..10).unwrap_or("unknown");
    if is_stale_research_entry(entry, now) {
        format!(
            "- id={} day={} host={} bucket={} stale_research=true (>{}d) text={}",
            entry.id, day, entry.host, entry.bucket, STALE_RESEARCH_DAYS, entry.text
        )
    } else {
        format!(
            "- id={} day={} host={} bucket={} text={}",
            entry.id, day, entry.host, entry.bucket, entry.text
        )
    }
}

fn format_consolidation_chunk_user_prompt(
    scope: &str,
    known_projects: &[String],
    reality_anchor: Option<&str>,
    chunk: &[MemoryEntry],
    now: DateTime<Utc>,
) -> String {
    let mut lines = Vec::with_capacity(chunk.len() + 5);
    lines.push(format!("scope: {scope}"));
    if !known_projects.is_empty() {
        lines.push(format!("known_projects: {}", known_projects.join(", ")));
    }
    if let Some(anchor) = reality_anchor.map(str::trim).filter(|s| !s.is_empty()) {
        lines.push("[Project Reality Anchor]".to_owned());
        lines.push(anchor.to_owned());
    }
    lines.push("[Active Entries]".to_owned());
    for entry in chunk {
        lines.push(format_consolidation_entry_line(entry, now));
    }
    lines.join("\n")
}

/// Run L2 memory consolidation using System 2 (OpenCode Go DeepSeek Flash, zero AGY quota).
pub fn consolidate_memory(
    config: &SupervisorConfig,
    opts: &ConsolidateOptions,
) -> Result<ConsolidateReport> {
    let Some(api_key) = config
        .opencode_go_api_key
        .as_deref()
        .filter(|k| !k.is_empty())
    else {
        return Err("OPENCODE_GO_API_KEY_MISSING".into());
    };
    let client =
        OpenCodeGoClient::new(api_key.to_owned()).with_model(config.opencode_model.clone());

    consolidate_memory_with_planner(opts, |scope, known_projects, entries| {
        let is_global = scope == "global";
        let sys = if is_global {
            CONSOLIDATE_GLOBAL_SYSTEM_PROMPT
        } else {
            CONSOLIDATE_PROJECT_SYSTEM_PROMPT
        };
        let reality_anchor = if is_global {
            None
        } else {
            collect_project_reality_context(&opts.memory_root, scope)
        };
        let now = DateTime::<Utc>::from(std::time::SystemTime::now());

        // Process sequentially in batches of 6 entries with 4096 max_tokens so reasoning models
        // (deepseek-v4.1-flash) reliably finish JSON output without truncating or timing out.
        const CHUNK_SIZE: usize = 6;
        let mut combined = ConsolidationPlan::default();
        let mut summaries = Vec::new();
        for (chunk_idx, chunk) in entries.chunks(CHUNK_SIZE).enumerate() {
            let user = format_consolidation_chunk_user_prompt(
                scope,
                known_projects,
                reality_anchor.as_deref(),
                chunk,
                now,
            );
            let session_id = format!("loop-mem-consolidate-{scope}-{chunk_idx}-{}", model::now());
            let completion = client.chat(
                &session_id,
                &[ChatMessage::system(sys), ChatMessage::user(user)],
                &[],
                Some(4096),
            )?;
            let part = parse_consolidation_plan(&completion.content.unwrap_or_default());
            combined.archive_ids.extend(part.archive_ids);
            combined.demote.extend(part.demote);
            combined.merge.extend(part.merge);
            combined.promote_to_global.extend(part.promote_to_global);
            if !part.summary.trim().is_empty() {
                summaries.push(part.summary.trim().to_owned());
            }
        }
        if !summaries.is_empty() {
            combined.summary = summaries.join("；");
        }
        Ok(combined)
    })
    .map(|mut report| {
        if !opts.dry_run && report.scope != "global" {
            let cap_root =
                crate::engine::capsules::capsules_root_for_memory_root(&opts.memory_root);
            if let Ok((updated, pruned)) =
                consolidate_skills_for_project(config, &opts.memory_root, &cap_root, &report.scope)
            {
                report.skills_updated = updated;
                report.skills_pruned = pruned;
                if updated > 0 || pruned > 0 {
                    report.summary = format!(
                        "{}（技能蒸馏 {} 条，淘汰过期 {} 条）",
                        report.summary, updated, pruned
                    );
                }
            }
        }
        report
    })
}

fn consolidate_memory_with_planner<F>(
    opts: &ConsolidateOptions,
    mut planner: F,
) -> Result<ConsolidateReport>
where
    F: FnMut(&str, &[String], &[MemoryEntry]) -> Result<ConsolidationPlan>,
{
    let normalized_scope = opts
        .project
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
        .map(sanitize_project);
    let scope_label = normalized_scope
        .clone()
        .unwrap_or_else(|| "global".to_owned());

    let scope_vec = vec![scope_label.clone()];
    let entries =
        collect_ranked_whitelist_entries(&opts.memory_root, &scope_vec, None, None, false);
    let scanned_entries = entries.len();
    if entries.is_empty() {
        return Ok(ConsolidateReport {
            scope: scope_label,
            dry_run: opts.dry_run,
            scanned_entries: 0,
            remaining_entries: 0,
            merged_count: 0,
            archived_count: 0,
            demoted_to_project: 0,
            promoted_to_global: 0,
            skills_updated: 0,
            skills_pruned: 0,
            summary: "当前作用域暂无活跃记忆条目".to_owned(),
            actions: Vec::new(),
        });
    }

    let mut known_projects_set = BTreeSet::new();
    for rel in collect_local_markdown(&opts.memory_root).keys() {
        let (proj, _) = infer_project_bucket_from_rel(rel);
        if proj != "global" {
            known_projects_set.insert(proj);
        }
    }
    let known_projects: Vec<String> = known_projects_set.into_iter().collect();

    let by_id: BTreeMap<String, MemoryEntry> =
        entries.iter().map(|e| (e.id.clone(), e.clone())).collect();
    let plan = planner(&scope_label, &known_projects, &entries)?;

    let host_label = if opts.host.trim().is_empty() {
        detect_host_label()
    } else {
        normalize_host_label(&opts.host).unwrap_or_else(|| opts.host.trim().to_owned())
    };

    let mut consumed_ids = BTreeSet::new();
    let mut actions = Vec::new();
    let mut demoted_to_project = 0usize;
    let mut merged_count = 0usize;
    let mut promoted_to_global = 0usize;
    let mut archived_count = 0usize;

    // 1. Demote leaked project entries out of `global/`
    if scope_label == "global" {
        for item in plan.demote {
            let id = item.id.trim().to_owned();
            let target_proj = sanitize_project(&item.target_project);
            if target_proj == "global"
                || !by_id.contains_key(&id)
                || !consumed_ids.insert(id.clone())
            {
                continue;
            }
            let orig = &by_id[&id];
            let bucket = item
                .bucket
                .as_deref()
                .and_then(|b| resolve_bucket(b).ok())
                .unwrap_or(if orig.bucket == "research" {
                    "research"
                } else {
                    "decisions"
                });
            if !opts.dry_run {
                let _ = append_entry(
                    &opts.memory_root,
                    Some(&target_proj),
                    bucket,
                    &orig.host,
                    orig.task_ref.as_deref(),
                    &orig.text,
                );
                let _ = delete_entry(&opts.memory_root, &id);
            }
            demoted_to_project += 1;
            actions.push(ConsolidateAction {
                kind: "demote".to_owned(),
                target_project: target_proj,
                bucket: bucket.to_owned(),
                text: orig.text.clone(),
                replaces_ids: vec![id],
            });
        }
    }

    // 2. Merge fragmented entries within the active scope
    for item in plan.merge {
        let text = item.text.trim().to_owned();
        if text.is_empty() {
            continue;
        }
        let valid_ids: Vec<String> = item
            .replaces_ids
            .into_iter()
            .map(|s| s.trim().to_owned())
            .filter(|id| by_id.contains_key(id) && !consumed_ids.contains(id))
            .collect();
        if valid_ids.is_empty() {
            continue;
        }
        let bucket = resolve_bucket(&item.bucket).unwrap_or("decisions");
        if !opts.dry_run {
            let target = (scope_label != "global").then_some(scope_label.as_str());
            let merged_id =
                append_entry(&opts.memory_root, target, bucket, &host_label, None, &text)
                    .map(|e| e.id)
                    .unwrap_or_default();
            for id in &valid_ids {
                let _ = mutate_entry_by_id(&opts.memory_root, id, |entry| {
                    entry.deleted = true;
                    if !merged_id.is_empty() && merged_id != entry.id {
                        entry.superseded_by = Some(merged_id.clone());
                    }
                    entry.updated_at = advance_timestamp_after(entry.effective_updated_at());
                });
            }
        }
        for id in &valid_ids {
            consumed_ids.insert(id.clone());
        }
        merged_count += 1;
        archived_count += valid_ids.len();
        actions.push(ConsolidateAction {
            kind: "merge".to_owned(),
            target_project: scope_label.clone(),
            bucket: bucket.to_owned(),
            text,
            replaces_ids: valid_ids,
        });
    }

    // 3. Promote rare cross-project iron rules to `global/`
    if scope_label != "global" {
        for item in plan.promote_to_global {
            let text = item.text.trim().to_owned();
            if text.is_empty() {
                continue;
            }
            let valid_ids: Vec<String> = item
                .replaces_ids
                .into_iter()
                .map(|s| s.trim().to_owned())
                .filter(|id| by_id.contains_key(id) && !consumed_ids.contains(id))
                .collect();
            let bucket = resolve_bucket(&item.bucket).unwrap_or("decisions");
            if !opts.dry_run {
                let _ = append_entry(&opts.memory_root, None, bucket, &host_label, None, &text);
                for id in &valid_ids {
                    let _ = delete_entry(&opts.memory_root, id);
                }
            }
            for id in &valid_ids {
                consumed_ids.insert(id.clone());
            }
            promoted_to_global += 1;
            archived_count += valid_ids.len();
            actions.push(ConsolidateAction {
                kind: "promote_to_global".to_owned(),
                target_project: "global".to_owned(),
                bucket: bucket.to_owned(),
                text,
                replaces_ids: valid_ids,
            });
        }
    }

    // 4. Archive explicitly superseded/redundant IDs
    for raw_id in plan.archive_ids {
        let id = raw_id.trim().to_owned();
        if !by_id.contains_key(&id) || !consumed_ids.insert(id.clone()) {
            continue;
        }
        let orig = &by_id[&id];
        if !opts.dry_run {
            let _ = delete_entry(&opts.memory_root, &id);
        }
        archived_count += 1;
        actions.push(ConsolidateAction {
            kind: "archive".to_owned(),
            target_project: scope_label.clone(),
            bucket: orig.bucket.clone(),
            text: orig.text.clone(),
            replaces_ids: vec![id],
        });
    }

    if !opts.dry_run && scope_label != "global" {
        let _ = self_heal_v2_entries(&opts.memory_root, &scope_vec);
    }
    let remaining_entries = if opts.dry_run {
        scanned_entries
            .saturating_sub(consumed_ids.len())
            .saturating_add(merged_count)
    } else {
        collect_ranked_whitelist_entries(&opts.memory_root, &scope_vec, None, None, false).len()
    };

    let summary = if !plan.summary.trim().is_empty() {
        plan.summary.trim().to_owned()
    } else if actions.is_empty() {
        format!("{scope_label} 记忆池已较精简，无需调整")
    } else {
        format!(
            "整理完成：合并 {merged_count} 组、归档 {archived_count} 条、下沉 {demoted_to_project} 条、上浮 {promoted_to_global} 条"
        )
    };

    Ok(ConsolidateReport {
        scope: scope_label,
        dry_run: opts.dry_run,
        scanned_entries,
        remaining_entries,
        merged_count,
        archived_count,
        demoted_to_project,
        promoted_to_global,
        skills_updated: 0,
        skills_pruned: 0,
        summary,
        actions,
    })
}

/// Minimum active entries in `global` before background auto-consolidation triggers.
pub const AUTO_CONSOLIDATE_GLOBAL_THRESHOLD: usize = 8;
/// Minimum active entries in a project scope before background auto-consolidation triggers.
pub const AUTO_CONSOLIDATE_PROJECT_THRESHOLD: usize = 40;
/// Per-scope cooldown in seconds for background auto-consolidation (24 hours).
pub const AUTO_CONSOLIDATE_COOLDOWN_SECS: u64 = 86_400;
/// Polling interval in seconds for the background auto-consolidate watcher (10 minutes).
const AUTO_CONSOLIDATE_POLL_SECS: u64 = 600;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct AutoConsolidateState {
    #[serde(default)]
    last_run_unix: BTreeMap<String, u64>,
}

fn auto_consolidate_state_path(memory_root: &Path) -> PathBuf {
    memory_root.join(".auto-consolidate-state.json")
}

fn load_auto_consolidate_state(memory_root: &Path) -> AutoConsolidateState {
    let path = auto_consolidate_state_path(memory_root);
    fs::read_to_string(&path)
        .ok()
        .and_then(|raw| serde_json::from_str::<AutoConsolidateState>(&raw).ok())
        .unwrap_or_default()
}

fn save_auto_consolidate_state(memory_root: &Path, state: &AutoConsolidateState) {
    let path = auto_consolidate_state_path(memory_root);
    if let Ok(encoded) = serde_json::to_string_pretty(state) {
        let _ = write_atomic(&path, &format!("{encoded}\n"));
    }
}

/// List all scopes (`global` + active projects) along with their active (`deleted=0`) entry counts.
pub fn list_active_scope_counts(memory_root: &Path) -> Vec<(String, usize)> {
    let mut scopes = BTreeSet::new();
    scopes.insert("global".to_owned());
    for rel in collect_local_markdown(memory_root).keys() {
        if is_archive_rel_path(rel) {
            continue;
        }
        let (proj, _) = infer_project_bucket_from_rel(rel);
        scopes.insert(proj);
    }
    let mut counts: Vec<(String, usize)> = scopes
        .into_iter()
        .map(|scope| {
            let active = collect_ranked_whitelist_entries(
                memory_root,
                std::slice::from_ref(&scope),
                None,
                None,
                false,
            )
            .len();
            (scope, active)
        })
        .filter(|(_, active)| *active > 0)
        .collect();
    counts.sort_by(|a, b| {
        let a_global = a.0 == "global";
        let b_global = b.0 == "global";
        b_global
            .cmp(&a_global)
            .then_with(|| b.1.cmp(&a.1))
            .then_with(|| a.0.cmp(&b.0))
    });
    counts
}

/// Consolidate `global` and all active project scopes with at least `min_entries` active entries.
pub fn consolidate_all_active_scopes(
    config: &SupervisorConfig,
    memory_root: &Path,
    host: &str,
    dry_run: bool,
    min_entries: usize,
) -> Result<Vec<ConsolidateReport>> {
    let scopes = list_active_scope_counts(memory_root);
    let mut reports = Vec::new();
    for (scope, active_count) in scopes {
        if scope != "global" && active_count < min_entries.max(1) {
            continue;
        }
        let opts = ConsolidateOptions {
            memory_root: memory_root.to_path_buf(),
            project: Some(scope),
            host: host.to_owned(),
            dry_run,
        };
        reports.push(consolidate_memory(config, &opts)?);
    }
    Ok(reports)
}

/// Select the highest-priority scope eligible for background auto-consolidation.
fn pick_next_auto_consolidate_scope(
    memory_root: &Path,
    state: &AutoConsolidateState,
    now_unix: u64,
) -> Option<String> {
    let counts = list_active_scope_counts(memory_root);
    let mut best_project: Option<(String, usize)> = None;
    for (scope, active) in counts {
        let last = state.last_run_unix.get(&scope).copied().unwrap_or(0);
        if now_unix.saturating_sub(last) < AUTO_CONSOLIDATE_COOLDOWN_SECS {
            continue;
        }
        if scope == "global" {
            if active > AUTO_CONSOLIDATE_GLOBAL_THRESHOLD {
                return Some(scope);
            }
        } else if active >= AUTO_CONSOLIDATE_PROJECT_THRESHOLD
            && best_project.as_ref().is_none_or(|(_, cnt)| active > *cnt)
        {
            best_project = Some((scope, active));
        }
    }
    best_project.map(|(scope, _)| scope)
}

/// Run at most one idle background memory consolidation pass (System 2 DeepSeek Flash, zero AGY quota).
pub fn check_and_run_auto_consolidate_once(
    store: &crate::engine::Store,
) -> Result<Option<ConsolidateReport>> {
    if std::env::var("LOOP_AUTO_CONSOLIDATE_DISABLED").as_deref() == Ok("1") {
        return Ok(None);
    }
    if store.active_task_count()? > 0 {
        return Ok(None);
    }
    let sup_cfg = SupervisorConfig::load();
    if sup_cfg
        .opencode_go_api_key
        .as_deref()
        .map(str::trim)
        .is_none_or(str::is_empty)
    {
        return Ok(None);
    }
    let root = memory_root_for_db(store.path());
    let mut state = load_auto_consolidate_state(&root);
    let now_unix = model::unix_now();
    let Some(scope) = pick_next_auto_consolidate_scope(&root, &state, now_unix) else {
        return Ok(None);
    };
    let opts = ConsolidateOptions {
        memory_root: root.clone(),
        project: Some(scope.clone()),
        host: detect_host_label(),
        dry_run: false,
    };
    let report = consolidate_memory(&sup_cfg, &opts)?;
    state.last_run_unix.insert(scope, model::unix_now());
    save_auto_consolidate_state(&root, &state);
    let has_mutations = report.merged_count > 0
        || report.archived_count > 0
        || report.demoted_to_project > 0
        || report.promoted_to_global > 0
        || report.skills_updated > 0
        || report.skills_pruned > 0;
    if has_mutations && let Some(peer) = default_sync_peer() {
        let _ = sync_with_peer(&root, &peer);
    }
    Ok(Some(report))
}

/// Spawn the lightweight background memory consolidation watcher inside `loop-engine`.
/// Runs at most 1 bloated scope per 24h when idle, using System 2 DeepSeek Flash (zero AGY quota).
pub fn spawn_auto_consolidate_watcher(
    store: std::sync::Arc<crate::engine::Store>,
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
) -> std::thread::JoinHandle<()> {
    std::thread::Builder::new()
        .name("loop-mem-consolidate".into())
        .spawn(move || {
            while !stop.load(Ordering::Acquire) {
                for _ in 0..AUTO_CONSOLIDATE_POLL_SECS {
                    if stop.load(Ordering::Acquire) {
                        return;
                    }
                    std::thread::sleep(std::time::Duration::from_secs(1));
                }
                let _ = check_and_run_auto_consolidate_once(&store);
            }
        })
        .expect("spawn loop-mem-consolidate thread")
}

// MARK: - Self-Evolving Skills Consolidation & Direct Learning (DeepSeek Flash, Zero AGY Cost)

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LearnSkillOptions {
    pub memory_root: PathBuf,
    pub capsules_root: PathBuf,
    pub capsule_id: Option<String>,
    pub workspace: Option<PathBuf>,
    pub text: Option<String>,
    pub url: Option<String>,
    pub file_path: Option<PathBuf>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LearnSkillReport {
    pub capsule_id: String,
    pub capsule_name: String,
    pub source_kind: String,
    pub source_hint: String,
    pub before_count: usize,
    pub after_count: usize,
    pub skills: Vec<crate::engine::capsules::CapsuleSkill>,
    pub summary: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
struct SkillRewritePlan {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    skills: Vec<SkillDraftItem>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    summary: String,
}

#[derive(Clone, Debug, Deserialize)]
struct SkillDraftItem {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    id: String,
    title: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    body: String,
}

fn parse_skill_rewrite_plan(raw: &str) -> SkillRewritePlan {
    let trimmed = raw.trim();
    let unwrapped = if let Some(rest) = trimmed.strip_prefix("```") {
        let body = rest
            .strip_prefix("json")
            .or_else(|| rest.strip_prefix("JSON"))
            .unwrap_or(rest)
            .trim_start_matches(['\r', '\n']);
        body.strip_suffix("```").unwrap_or(body).trim()
    } else {
        trimmed
    };
    if let Ok(plan) = serde_json::from_str::<SkillRewritePlan>(unwrapped) {
        return plan;
    }
    if let (Some(start), Some(end)) = (unwrapped.find('{'), unwrapped.rfind('}'))
        && start < end
        && let Ok(plan) = serde_json::from_str::<SkillRewritePlan>(&unwrapped[start..=end])
    {
        return plan;
    }
    SkillRewritePlan::default()
}

/// Strip HTML tags, scripts, and styles into compact readable plain text.
pub fn strip_html_to_text(raw: &str) -> String {
    let mut lower_buf = String::new();
    let mut cleaned = raw.to_owned();
    for tag in ["script", "style", "noscript"] {
        let open_pat = format!("<{tag}");
        let close_pat = format!("</{tag}>");
        loop {
            lower_buf.clear();
            lower_buf.push_str(&cleaned.to_ascii_lowercase());
            let Some(start) = lower_buf.find(&open_pat) else {
                break;
            };
            let end = lower_buf[start..]
                .find(&close_pat)
                .map(|rel| start + rel + close_pat.len())
                .unwrap_or(cleaned.len());
            cleaned.replace_range(start..end, " ");
        }
    }
    let mut out = String::with_capacity(cleaned.len().min(16_384));
    let mut in_tag = false;
    for ch in cleaned.chars() {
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
    out.replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn ingest_skill_source(opts: &LearnSkillOptions) -> Result<(String, String, String, String)> {
    let mut parts: Vec<String> = Vec::new();
    let mut raw_parts: Vec<String> = Vec::new();
    let mut source_kind = "text".to_owned();
    let mut source_hint = String::new();

    let mut resolved_url = opts
        .url
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let mut resolved_file = opts.file_path.clone();
    let inline_text = opts
        .text
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    if resolved_url.is_none()
        && resolved_file.is_none()
        && let Some(ref txt) = inline_text
    {
        let trimmed = txt.trim();
        if !trimmed.contains(char::is_whitespace) {
            if trimmed.starts_with("https://") || trimmed.starts_with("http://") {
                resolved_url = Some(trimmed.to_owned());
            } else {
                let expanded = expand_tilde_path(trimmed);
                if expanded.is_file() {
                    resolved_file = Some(expanded);
                }
            }
        }
    }

    if let Some(ref url) = resolved_url {
        if !url.starts_with("https://") {
            return Err("LEARN_URL_MUST_BE_HTTPS".into());
        }
        let fetched =
            crate::engine::supervisor::http_client::get_text(url, &[], 15, 256 * 1024)?.body;
        let plain = if fetched.contains('<') && fetched.contains('>') {
            strip_html_to_text(&fetched)
        } else {
            fetched
        };
        let clipped: String = plain.chars().take(10_000).collect();
        if clipped.trim().is_empty() {
            return Err("LEARN_URL_EMPTY_CONTENT".into());
        }
        source_kind = "url".to_owned();
        source_hint = url.chars().take(120).collect();
        raw_parts.push(clipped.clone());
        parts.push(format!("[URL: {url}]\n{clipped}"));
    }

    if let Some(ref file) = resolved_file {
        let expanded = expand_tilde_path(&file.to_string_lossy());
        let bytes = fs::read(&expanded).map_err(|e| format!("LEARN_FILE_READ:{e}"))?;
        let text = String::from_utf8_lossy(&bytes);
        let clipped: String = text.chars().take(12_000).collect();
        if clipped.trim().is_empty() {
            return Err("LEARN_FILE_EMPTY".into());
        }
        source_kind = if resolved_url.is_some() {
            "mixed".to_owned()
        } else {
            "file".to_owned()
        };
        source_hint = expanded
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("document")
            .chars()
            .take(120)
            .collect();
        raw_parts.push(clipped.clone());
        parts.push(format!("[File: {}]\n{clipped}", expanded.display()));
    }

    if let Some(ref txt) = inline_text {
        let redundant = resolved_url.as_deref() == Some(txt.as_str())
            || resolved_file
                .as_ref()
                .is_some_and(|f| f.to_string_lossy() == txt.as_str());
        if !redundant {
            let clipped: String = txt.chars().take(8_000).collect();
            if source_hint.is_empty() {
                source_hint = clipped
                    .lines()
                    .next()
                    .unwrap_or("text")
                    .chars()
                    .take(60)
                    .collect();
            }
            raw_parts.push(clipped.clone());
            parts.push(format!("[Note]\n{clipped}"));
        }
    }

    if parts.is_empty() {
        return Err("LEARN_INPUT_REQUIRED".into());
    }
    let material = parts.join("\n\n");
    let routing_sample: String = raw_parts.join("\n\n").chars().take(800).collect();
    Ok((source_kind, source_hint, material, routing_sample))
}

fn expand_tilde_path(raw: &str) -> PathBuf {
    if let Some(rest) = raw.strip_prefix("~/")
        && let Some(home) = std::env::var_os("HOME")
    {
        return PathBuf::from(home).join(rest);
    }
    PathBuf::from(raw)
}

fn merge_planned_skills(
    existing: &[crate::engine::capsules::CapsuleSkill],
    planned: Vec<SkillDraftItem>,
    source_hint: Option<&str>,
) -> Vec<crate::engine::capsules::CapsuleSkill> {
    let now = model::now();
    let by_id: BTreeMap<String, &crate::engine::capsules::CapsuleSkill> =
        existing.iter().map(|s| (s.id.clone(), s)).collect();
    let by_title: BTreeMap<String, &crate::engine::capsules::CapsuleSkill> = existing
        .iter()
        .map(|s| (s.title.to_ascii_lowercase(), s))
        .collect();

    let mut out = Vec::new();
    for draft in planned {
        let prev = by_id.get(draft.id.trim()).copied().or_else(|| {
            by_title
                .get(&draft.title.trim().to_ascii_lowercase())
                .copied()
        });
        let changed = prev.is_none_or(|p| {
            p.title.trim() != draft.title.trim() || p.body.trim() != draft.body.trim()
        });
        let skill = crate::engine::capsules::CapsuleSkill {
            id: if !draft.id.trim().is_empty() {
                draft.id
            } else {
                prev.map(|p| p.id.clone()).unwrap_or_default()
            },
            title: draft.title,
            body: draft.body,
            paths: prev.map(|p| p.paths.clone()).unwrap_or_default(),
            always_on: prev.is_some_and(|p| p.always_on),
            hits: prev.map(|p| p.hits).unwrap_or(0),
            utility_score: prev.map(|p| p.utility_score).unwrap_or(0),
            created_at: prev
                .map(|p| p.created_at.clone())
                .unwrap_or_else(|| now.clone()),
            last_used_at: if changed {
                now.clone()
            } else {
                prev.map(|p| p.last_used_at.clone())
                    .unwrap_or_else(|| now.clone())
            },
            source_hint: if changed {
                source_hint
                    .map(str::to_owned)
                    .or_else(|| prev.and_then(|p| p.source_hint.clone()))
            } else {
                prev.and_then(|p| p.source_hint.clone())
            },
        };
        out.push(skill);
    }
    crate::engine::capsules::normalize_skill_list(out)
}

/// L2 background skill evolution: prunes stale (>30d, 0-hit) skills and distills/merges
/// durable SOPs from a project's consolidated memory into its matching capsule (<= 6 skills).
fn consolidate_skills_for_project(
    config: &SupervisorConfig,
    memory_root: &Path,
    capsules_root: &Path,
    project: &str,
) -> Result<(usize, usize)> {
    let Some(api_key) = config
        .opencode_go_api_key
        .as_deref()
        .filter(|k| !k.is_empty())
    else {
        return Ok((0, 0));
    };
    let capsules = crate::engine::capsules::ensure_builtin_capsules(capsules_root)?;
    let Some(capsule) = capsules.into_iter().find(|c| {
        c.memory_projects
            .iter()
            .any(|p| p.eq_ignore_ascii_case(project))
            || c.repos.iter().any(|r| r.eq_ignore_ascii_case(project))
    }) else {
        return Ok((0, 0));
    };

    let entries = collect_ranked_whitelist_entries(
        memory_root,
        &capsule.memory_projects,
        Some(project),
        None,
        false,
    );
    if entries.len() < 3 {
        return Ok((0, 0));
    }

    let existing = capsule.effective_skills();
    let (active_skills, pruned) = crate::engine::capsules::prune_stale_skills(
        existing,
        DateTime::<Utc>::from(std::time::SystemTime::now()),
    );
    let client =
        OpenCodeGoClient::new(api_key.to_owned()).with_model(config.opencode_model.clone());
    let sys = "You maintain a Loop Memory Capsule's procedural skills ledger (like an endogenous human brain skill set).\n\
        Given the capsule's current skills and its recent verified memory entries, distill ONLY genuinely recurring, reusable SOPs/workflows/iron rules into the unified skill list.\n\
        STRICT ANTI-BLOAT RULES:\n\
        - Total skills MUST be <= 6.\n\
        - MERGE OVER SPLIT: if a new pattern overlaps an existing skill's topic, REWRITE and enrich that existing skill in-place (keeping its `id`) instead of creating a new one.\n\
        - Keep every skill ultra-crisp in Simplified Chinese: `title` <= 36 chars, `body` <= 240 chars. Preserve exact English CLI commands, file paths, flags, and numbers verbatim.\n\
        - Do NOT turn one-off bug fixes or temporary status into skills. If no skill update is needed, return the existing skills unchanged.\n\
        Return ONLY valid JSON: {\"skills\": [{\"id\": \"existing-id-or-kebab-slug\", \"title\": \"...\", \"body\": \"...\"}], \"summary\": \"一句简短中文说明\"}";

    let mut user = format!(
        "capsule: {} ({})\ndescription: {}\n\n[Existing Skills ({}/{})]\n",
        capsule.id,
        capsule.name,
        capsule.description,
        active_skills.len(),
        crate::engine::capsules::MAX_CAPSULE_SKILLS
    );
    for sk in &active_skills {
        user.push_str(&format!(
            "- id={} hits={} title={} | body={}\n",
            sk.id, sk.hits, sk.title, sk.body
        ));
    }
    user.push_str("\n[Verified Project Memory]\n");
    for entry in entries.iter().take(20) {
        user.push_str(&format!("- [{}] {}\n", entry.bucket, entry.text));
    }

    let session_id = format!("loop-skill-consolidate-{}-{}", capsule.id, model::now());
    let completion = client.chat(
        &session_id,
        &[ChatMessage::system(sys), ChatMessage::user(user)],
        &[],
        Some(2048),
    )?;
    let plan = parse_skill_rewrite_plan(&completion.content.unwrap_or_default());
    if plan.skills.is_empty() {
        if pruned > 0 {
            let _ = crate::engine::capsules::replace_capsule_skills(
                capsules_root,
                &capsule.id,
                active_skills,
            )?;
        }
        return Ok((0, pruned));
    }
    let merged = merge_planned_skills(&active_skills, plan.skills, Some("L2 自动蒸馏"));
    if merged.is_empty() {
        return Ok((0, pruned));
    }
    let changed_count = merged
        .iter()
        .filter(|sk| {
            !active_skills
                .iter()
                .any(|old| old.id == sk.id && old.title == sk.title && old.body == sk.body)
        })
        .count();
    if changed_count > 0 || pruned > 0 || merged.len() != active_skills.len() {
        let _ =
            crate::engine::capsules::replace_capsule_skills(capsules_root, &capsule.id, merged)?;
    }
    Ok((changed_count, pruned))
}

/// Directly teach Loop a skill from text, an HTTPS URL, or a local document/file.
/// Distills and merges in-place into the target capsule (<= 6 skills) via DeepSeek Flash.
pub fn learn_skill_from_input(
    config: &SupervisorConfig,
    opts: &LearnSkillOptions,
) -> Result<LearnSkillReport> {
    let Some(api_key) = config
        .opencode_go_api_key
        .as_deref()
        .filter(|k| !k.is_empty())
    else {
        return Err("OPENCODE_GO_API_KEY_MISSING".into());
    };
    let client =
        OpenCodeGoClient::new(api_key.to_owned()).with_model(config.opencode_model.clone());

    learn_skill_with_planner(
        opts,
        true,
        |capsule, existing, source_kind, source_hint, material| {
            let sys = "You are Loop's skill acquisition engine. The user sent material (a note, web article, or document) so Loop learns a reusable procedural skill.\n\
                Distill the actionable workflow, rules, commands, or decision criteria from the material and integrate it into the capsule's unified skill ledger.\n\
                STRICT ANTI-BLOAT RULES:\n\
                - Total skills returned MUST be <= 6.\n\
                - MERGE OVER SPLIT: if the new material refines or overlaps an existing skill, REWRITE that existing skill in-place (preserving its `id`) instead of adding a duplicate.\n\
                - If already at 6 skills and the new skill is distinct, merge the two closest existing skills or evict the least useful one so total stays <= 6.\n\
                - Write every skill in crisp Simplified Chinese (`title` <= 36 chars, `body` <= 240 chars), keeping exact English commands, APIs, paths, flags, and numbers verbatim.\n\
                - Preserve all unrelated existing skills intact.\n\
                Return ONLY valid JSON: {\"skills\": [{\"id\": \"existing-id-or-kebab-slug\", \"title\": \"...\", \"body\": \"...\"}], \"summary\": \"一句简短中文总结学到了什么\"}";

            let mut user = format!(
                "capsule: {} ({})\ndescription: {}\nsource_kind: {}\nsource_hint: {}\n\n[Existing Skills ({}/{})]\n",
                capsule.id,
                capsule.name,
                capsule.description,
                source_kind,
                source_hint,
                existing.len(),
                crate::engine::capsules::MAX_CAPSULE_SKILLS
            );
            for sk in existing {
                user.push_str(&format!(
                    "- id={} hits={} title={} | body={}\n",
                    sk.id, sk.hits, sk.title, sk.body
                ));
            }
            user.push_str("\n[Material To Learn]\n");
            user.push_str(material);

            let session_id = format!("loop-skill-learn-{}-{}", capsule.id, model::now());
            let completion = client.chat(
                &session_id,
                &[ChatMessage::system(sys), ChatMessage::user(user)],
                &[],
                Some(2048),
            )?;
            let plan = parse_skill_rewrite_plan(&completion.content.unwrap_or_default());
            if plan.skills.is_empty() {
                return Err("LEARN_SKILL_EMPTY_PLAN".into());
            }
            Ok(plan)
        },
    )
}

fn learn_skill_with_planner<F>(
    opts: &LearnSkillOptions,
    allow_jev: bool,
    mut planner: F,
) -> Result<LearnSkillReport>
where
    F: FnMut(
        &crate::engine::capsules::MemoryCapsule,
        &[crate::engine::capsules::CapsuleSkill],
        &str,
        &str,
        &str,
    ) -> Result<SkillRewritePlan>,
{
    let (source_kind, source_hint, material, routing_sample) = ingest_skill_source(opts)?;
    let requested_cap = opts
        .capsule_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let resolution = crate::engine::capsules::resolve_capsule_for_learning(
        &opts.capsules_root,
        requested_cap,
        &routing_sample,
        opts.workspace.as_deref(),
        allow_jev,
    )?;
    let capsule = resolution
        .capsule
        .ok_or_else(|| "LEARN_CAPSULE_UNRESOLVED".to_owned())?;
    let is_new_auto = resolution.mode == "auto_incubated";

    let existing = capsule.effective_skills();
    let before_count = existing.len();
    let plan = planner(&capsule, &existing, &source_kind, &source_hint, &material)?;
    let merged = merge_planned_skills(&existing, plan.skills, Some(&source_hint));
    if merged.is_empty() {
        return Err("LEARN_SKILL_EMPTY_RESULT".into());
    }
    let saved = crate::engine::capsules::commit_learned_capsule_skills(
        &opts.capsules_root,
        &capsule,
        is_new_auto,
        merged,
    )?;
    let summary = if !plan.summary.trim().is_empty() {
        plan.summary.trim().to_owned()
    } else {
        format!(
            "已将新技能吸收至「{}」（{}/{}）",
            saved.name,
            saved.learned_skills.len(),
            crate::engine::capsules::MAX_CAPSULE_SKILLS
        )
    };
    Ok(LearnSkillReport {
        capsule_id: saved.id,
        capsule_name: saved.name,
        source_kind,
        source_hint,
        before_count,
        after_count: saved.learned_skills.len(),
        skills: saved.learned_skills,
        summary,
    })
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BackfillOptions {
    pub db_path: PathBuf,
    pub memory_root: PathBuf,
    pub days: u32,
    pub limit: usize,
    pub project: Option<String>,
    pub host: String,
    pub dry_run: bool,
    pub min_result_chars: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackfillCandidate {
    pub task_ref: String,
    pub project: String,
    pub target_project: Option<String>,
    pub workspace: String,
    pub host: String,
    pub title: String,
    pub prompt: String,
    pub result_text: String,
    pub completed_at: String,
    pub result_chars: usize,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackfillBucketCounts {
    pub decisions: usize,
    pub research: usize,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BackfillTaskOutcome {
    pub task_ref: String,
    pub project: String,
    pub completed_at: String,
    pub result_chars: usize,
    pub status: String,
    pub entries_added: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BackfillReport {
    pub db_path: String,
    pub memory_root: String,
    pub days: u32,
    pub limit: usize,
    pub project_filter: Option<String>,
    pub host: String,
    pub dry_run: bool,
    pub scanned_tasks: usize,
    pub skipped_existing: usize,
    pub skipped_ephemeral: usize,
    pub eligible_tasks: usize,
    pub distilled_tasks: usize,
    pub empty_distillations: usize,
    pub failed_tasks: usize,
    pub entries_added_total: usize,
    pub by_project: BTreeMap<String, BackfillBucketCounts>,
    pub tasks: Vec<BackfillTaskOutcome>,
}

/// Strip any previously injected `[Loop Shared Memory ...]` / `[Loop Runtime Capabilities]`
/// header before `[User Task]` so System 2 and UI projections see only the actual user request.
pub fn strip_injected_memory_prefix(prompt: &str) -> &str {
    let mut rest = prompt.trim();
    if rest.starts_with(GLOBAL_IRON_RULES_HEADER)
        || rest.starts_with("[Loop Global Iron Rules")
        || rest.starts_with("[Loop Shared Memory")
        || rest.starts_with(MEMORY_INDEX_HEADER_PREFIX)
        || rest.starts_with(ACTIVE_MEMORY_CAPSULE_PREFIX)
        || rest.starts_with(LIVE_REPO_FACTS_HEADER)
        || rest.starts_with(WORKSPACE_LAYOUT_HEADER)
        || rest.starts_with("[Loop Runtime Capabilities]")
    {
        let after_cap = find_standalone_line_marker(rest, "[Loop Runtime Capabilities]", 0)
            .map(|(_, end)| end)
            .unwrap_or(0);
        if let Some((_, end)) = find_standalone_line_marker(rest, "[User Task]", after_cap) {
            rest = rest[end..].trim();
        } else if let Some((_, end)) = find_standalone_line_marker(rest, "[User Task]", 0) {
            rest = rest[end..].trim();
        }
    } else if let Some((0, end)) = find_standalone_line_marker(rest, "[User Task]", 0) {
        rest = rest[end..].trim();
    }
    if rest.starts_with("[Upstream Task Context")
        && let Some((_, end)) = rfind_standalone_line_marker(rest, "[Your Task]")
    {
        rest = rest[end..].trim();
    }
    if let Some((entry_start, _)) = find_standalone_line_marker(rest, ENTRY_CONTEXT_HEADER, 0) {
        let head = rest[..entry_start].trim_end();
        if !head.is_empty() {
            rest = head;
        }
    }
    rest
}

/// Collect all `task_ref`s already present in any Markdown file under `root` (including active,
/// archived, and tombstoned entries) so historical backfill is strictly idempotent.
pub fn collect_existing_task_refs(root: &Path) -> BTreeSet<String> {
    let mut seen = BTreeSet::new();
    for (rel, content) in collect_local_markdown(root) {
        let (project, bucket) = infer_project_bucket_from_rel(&rel);
        let (_, entries) = parse_markdown_document(&content, &project, &bucket);
        for entry in entries {
            if let Some(task_ref) = entry.task_ref.as_deref().map(str::trim)
                && !task_ref.is_empty()
                && task_ref != "-"
            {
                seen.insert(task_ref.to_owned());
            }
        }
    }
    seen
}

fn is_ephemeral_workspace(workspace: &str) -> bool {
    let trimmed = workspace.trim();
    trimmed == "/tmp"
        || trimmed.starts_with("/tmp/")
        || trimmed == "/private/tmp"
        || trimmed.starts_with("/private/tmp/")
        || trimmed == "/var/tmp"
        || trimmed.starts_with("/var/tmp/")
        || trimmed.contains("/.loop/worktrees/")
}

/// True when a workspace or project name represents an ephemeral scratch path or
/// bare user/node home directory that must not pollute shared project memory.
pub fn should_skip_workspace_distill(workspace: &str, project: &str) -> bool {
    let ws = workspace.trim();
    if ws.is_empty()
        || ws == "/"
        || is_ephemeral_workspace(ws)
        || workspace_memory::is_node_root(ws)
    {
        return true;
    }
    matches!(
        project.trim().to_ascii_lowercase().as_str(),
        "" | "tmp" | "pvxlabs"
    )
}

fn resolve_backfill_target_project(
    raw_project: &str,
    workspace: &str,
    raw_host: &str,
    host_label: &str,
) -> Option<String> {
    let trimmed = raw_project.trim();
    if trimmed.is_empty()
        || trimmed.eq_ignore_ascii_case("global")
        || trimmed.eq_ignore_ascii_case(raw_host.trim())
        || trimmed.eq_ignore_ascii_case(host_label)
    {
        return None;
    }
    if workspace_memory::is_node_root(workspace)
        && let Some(base) = Path::new(workspace).file_name().and_then(|n| n.to_str())
        && trimmed.eq_ignore_ascii_case(base)
    {
        return None;
    }
    let clean = sanitize_project(trimmed);
    (!clean.eq_ignore_ascii_case("global")).then_some(clean)
}

fn project_matches_filter(candidate: &BackfillCandidate, filter: &str) -> bool {
    let wanted = filter.trim();
    if wanted.is_empty() {
        return true;
    }
    let wanted_sanitized = sanitize_project(wanted);
    if wanted.eq_ignore_ascii_case("global") {
        return candidate.target_project.is_none()
            || candidate.project.eq_ignore_ascii_case("global");
    }
    candidate.project.eq_ignore_ascii_case(wanted)
        || candidate.target_project.as_deref().is_some_and(|p| {
            p.eq_ignore_ascii_case(wanted) || p.eq_ignore_ascii_case(&wanted_sanitized)
        })
}

/// Read-only query against `engine.sqlite3` returning recent `COMPLETED` tasks eligible for
/// historical memory distillation, ordered newest-first.
pub fn query_backfill_candidates(
    db_path: &Path,
    days: u32,
    limit: usize,
    project_filter: Option<&str>,
    min_result_chars: usize,
    host_override: &str,
) -> Result<(Vec<BackfillCandidate>, usize)> {
    if !db_path.is_file() {
        return Err(format!("BACKFILL_DB_NOT_FOUND:{}", db_path.display()));
    }
    let flags =
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = rusqlite::Connection::open_with_flags(db_path, flags)
        .map_err(|e| format!("BACKFILL_DB_OPEN:{e}"))?;
    let _ = conn.busy_timeout(std::time::Duration::from_secs(5));

    let cutoff = (DateTime::<Utc>::from(std::time::SystemTime::now())
        - ChronoDuration::days(days.max(1) as i64))
    .to_rfc3339_opts(SecondsFormat::Millis, true);

    let mut stmt = conn
        .prepare(
            "SELECT task_ref, project, workspace, host, title, prompt, result_text, \
                    COALESCE(completed_at, updated_at) AS done_at \
             FROM tasks \
             WHERE state = 'COMPLETED' \
               AND result_text IS NOT NULL \
               AND length(trim(result_text)) >= ?1 \
               AND COALESCE(completed_at, updated_at) >= ?2 \
             ORDER BY done_at DESC, task_ref DESC",
        )
        .map_err(|e| format!("BACKFILL_QUERY_PREPARE:{e}"))?;

    let rows = stmt
        .query_map(rusqlite::params![min_result_chars as i64, cutoff], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, String>(6)?,
                row.get::<_, String>(7)?,
            ))
        })
        .map_err(|e| format!("BACKFILL_QUERY_RUN:{e}"))?;

    let effective_host = if host_override.trim().is_empty() {
        detect_host_label()
    } else {
        normalize_host_label(host_override).unwrap_or_else(|| host_override.trim().to_owned())
    };
    let max_items = limit.max(1);
    let mut candidates = Vec::new();
    let mut skipped_ephemeral = 0usize;

    for row in rows {
        let (task_ref, project, workspace, raw_host, title, prompt, result_text, completed_at) =
            row.map_err(|e| format!("BACKFILL_QUERY_ROW:{e}"))?;
        let trimmed_result = result_text.trim();
        let result_chars = trimmed_result.chars().count();
        if result_chars < min_result_chars {
            continue;
        }
        if project_filter.is_none() && is_ephemeral_workspace(&workspace) {
            skipped_ephemeral += 1;
            continue;
        }
        let target_project =
            resolve_backfill_target_project(&project, &workspace, &raw_host, &effective_host);
        let candidate = BackfillCandidate {
            task_ref,
            project,
            target_project,
            workspace,
            host: effective_host.clone(),
            title,
            prompt,
            result_text,
            completed_at,
            result_chars,
        };
        if let Some(filter) = project_filter
            && !project_matches_filter(&candidate, filter)
        {
            continue;
        }
        candidates.push(candidate);
        if candidates.len() >= max_items {
            break;
        }
    }

    Ok((candidates, skipped_ephemeral))
}

/// Backfill historical completed tasks from `engine.sqlite3` into shared Markdown memory using
/// System 2 (`distill_task_completion` via OpenCode Go DeepSeek Flash, zero AGY cost).
pub fn backfill_from_engine_db(
    config: &SupervisorConfig,
    opts: &BackfillOptions,
) -> Result<BackfillReport> {
    if !opts.dry_run
        && config
            .opencode_go_api_key
            .as_deref()
            .map(str::trim)
            .filter(|k| !k.is_empty())
            .is_none()
    {
        return Err("BACKFILL_MISSING_OPENCODE_GO_API_KEY".into());
    }
    backfill_from_engine_db_with_distiller(opts, |candidate| {
        distill_task_completion(
            config,
            &opts.memory_root,
            &opts.host,
            candidate.target_project.as_deref(),
            &candidate.task_ref,
            &candidate.prompt,
            &candidate.result_text,
        )
    })
}

fn backfill_from_engine_db_with_distiller<F>(
    opts: &BackfillOptions,
    mut distiller: F,
) -> Result<BackfillReport>
where
    F: FnMut(&BackfillCandidate) -> Result<Vec<MemoryEntry>>,
{
    let host_label = if opts.host.trim().is_empty() {
        detect_host_label()
    } else {
        normalize_host_label(&opts.host).unwrap_or_else(|| opts.host.trim().to_owned())
    };
    let (candidates, skipped_ephemeral) = query_backfill_candidates(
        &opts.db_path,
        opts.days,
        opts.limit,
        opts.project.as_deref(),
        opts.min_result_chars,
        &host_label,
    )?;

    let mut existing_task_refs = collect_existing_task_refs(&opts.memory_root);
    let mut skipped_existing = 0usize;
    let mut eligible_tasks = 0usize;
    let mut distilled_tasks = 0usize;
    let mut empty_distillations = 0usize;
    let mut failed_tasks = 0usize;
    let mut entries_added_total = 0usize;
    let mut by_project: BTreeMap<String, BackfillBucketCounts> = BTreeMap::new();
    let mut tasks = Vec::with_capacity(candidates.len());

    let scanned_tasks = candidates.len();
    for (idx, candidate) in candidates.iter().enumerate() {
        let display_project = candidate
            .target_project
            .clone()
            .unwrap_or_else(|| "global".to_owned());
        if existing_task_refs.contains(&candidate.task_ref) {
            skipped_existing += 1;
            tasks.push(BackfillTaskOutcome {
                task_ref: candidate.task_ref.clone(),
                project: display_project,
                completed_at: candidate.completed_at.clone(),
                result_chars: candidate.result_chars,
                status: "skipped_existing".to_owned(),
                entries_added: 0,
                error: None,
            });
            continue;
        }
        eligible_tasks += 1;
        if opts.dry_run {
            tasks.push(BackfillTaskOutcome {
                task_ref: candidate.task_ref.clone(),
                project: display_project,
                completed_at: candidate.completed_at.clone(),
                result_chars: candidate.result_chars,
                status: "dry_run".to_owned(),
                entries_added: 0,
                error: None,
            });
            continue;
        }

        eprintln!(
            "[memory-backfill {}/{}] distilling {} ({})...",
            idx + 1,
            scanned_tasks,
            candidate.task_ref,
            display_project
        );
        match distiller(candidate) {
            Ok(entries) if entries.is_empty() => {
                empty_distillations += 1;
                tasks.push(BackfillTaskOutcome {
                    task_ref: candidate.task_ref.clone(),
                    project: display_project,
                    completed_at: candidate.completed_at.clone(),
                    result_chars: candidate.result_chars,
                    status: "skipped_empty".to_owned(),
                    entries_added: 0,
                    error: None,
                });
            }
            Ok(entries) => {
                distilled_tasks += 1;
                entries_added_total += entries.len();
                for entry in &entries {
                    let counts = by_project.entry(entry.project.clone()).or_default();
                    if entry.bucket == "research" {
                        counts.research += 1;
                    } else {
                        counts.decisions += 1;
                    }
                }
                existing_task_refs.insert(candidate.task_ref.clone());
                tasks.push(BackfillTaskOutcome {
                    task_ref: candidate.task_ref.clone(),
                    project: display_project,
                    completed_at: candidate.completed_at.clone(),
                    result_chars: candidate.result_chars,
                    status: "distilled".to_owned(),
                    entries_added: entries.len(),
                    error: None,
                });
            }
            Err(err) => {
                failed_tasks += 1;
                tasks.push(BackfillTaskOutcome {
                    task_ref: candidate.task_ref.clone(),
                    project: display_project,
                    completed_at: candidate.completed_at.clone(),
                    result_chars: candidate.result_chars,
                    status: "error".to_owned(),
                    entries_added: 0,
                    error: Some(err),
                });
            }
        }
    }

    Ok(BackfillReport {
        db_path: opts.db_path.to_string_lossy().into_owned(),
        memory_root: opts.memory_root.to_string_lossy().into_owned(),
        days: opts.days,
        limit: opts.limit,
        project_filter: opts.project.clone(),
        host: host_label,
        dry_run: opts.dry_run,
        scanned_tasks,
        skipped_existing,
        skipped_ephemeral,
        eligible_tasks,
        distilled_tasks,
        empty_distillations,
        failed_tasks,
        entries_added_total,
        by_project,
        tasks,
    })
}

/// Detect the peer SSH alias for cross-host iMac/Air <-> P620 Hub memory sync.
pub fn default_sync_peer() -> Option<String> {
    if let Ok(explicit) = std::env::var("LOOP_MEMORY_SYNC_PEER") {
        let trimmed = explicit.trim();
        if trimmed.eq_ignore_ascii_case("none") || trimmed.eq_ignore_ascii_case("off") {
            return None;
        }
        if !trimmed.is_empty() {
            return Some(trimmed.to_owned());
        }
    }
    if cfg!(target_os = "macos")
        && let Some(home) = std::env::var_os("HOME")
        && let Ok(cfg) = fs::read_to_string(PathBuf::from(home).join(".ssh/config"))
    {
        for line in cfg.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("Host ")
                && rest
                    .split_whitespace()
                    .any(|alias| alias.eq_ignore_ascii_case("p620"))
            {
                return Some("p620".to_owned());
            }
        }
    }
    None
}

fn should_fallback_to_legacy_python(exit_code: Option<i32>, stderr: &str) -> bool {
    if exit_code == Some(127) {
        return true;
    }
    let lower = stderr.to_ascii_lowercase();
    lower.contains("unknown_subcommand")
        || lower.contains("command not found")
        || lower.contains("not found")
        || lower.contains("no such file")
}

/// Bidirectionally sync `~/.local/share/loop/memory/` with an SSH Hub (`p620`) via a single-trip
/// locked `loop-supervisor memory-merge-stdin` call (falling back to legacy `python3` if the remote
/// node has not yet upgraded its `loop-supervisor` binary).
pub fn sync_with_peer(root: &Path, peer_alias: &str) -> Result<SyncReport> {
    let peer = peer_alias.trim();
    if peer.is_empty() {
        return Err("MEMORY_SYNC_PEER_REQUIRED".into());
    }
    let cap_root = crate::engine::capsules::capsules_root_for_memory_root(root);
    let mut local_snapshot = {
        let _lock = acquire_sync_lock(root)?;
        collect_local_markdown(root)
    };
    let local_caps = crate::engine::capsules::collect_local_capsules(&cap_root);
    let local_tombstones = crate::engine::capsules::load_capsule_tombstones(&cap_root);
    local_snapshot.insert(
        CAPSULE_SYNC_MANIFEST_KEY.to_owned(),
        encode_capsule_sync_manifest(&local_tombstones),
    );
    for (filename, content) in local_caps {
        local_snapshot.insert(format!("{CAPSULE_SYNC_PREFIX}{filename}"), content);
    }
    for (filename, content) in crate::engine::capsules::collect_local_capsule_ledgers(&cap_root) {
        local_snapshot.insert(format!("__capsule_ledger__/{filename}"), content);
    }
    let policy_dir = crate::engine::routing_policy::policy_dir_for_memory_root(root);
    if let Some(raw_policy) = crate::engine::routing_policy::read_valid_policy_snapshot(&policy_dir)
    {
        local_snapshot.insert(ROUTING_POLICY_SYNC_KEY.to_owned(), raw_policy);
    }

    let payload =
        serde_json::to_vec(&local_snapshot).map_err(|e| format!("MEMORY_SYNC_ENCODE:{e}"))?;
    let remote_cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" loop-supervisor memory-merge-stdin";

    let mut child = Command::new("/usr/bin/ssh")
        .args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            "-T",
            peer,
            remote_cmd,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("MEMORY_SYNC_SSH_EXEC:{e}"))?;

    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(&payload);
    }
    let out = child
        .wait_with_output()
        .map_err(|e| format!("MEMORY_SYNC_SSH_WAIT:{e}"))?;

    if out.status.success() {
        let remote_merged: BTreeMap<String, String> = serde_json::from_slice(&out.stdout)
            .map_err(|e| format!("MEMORY_SYNC_MERGE_DECODE:{e}"))?;
        let mut remote_md = BTreeMap::new();
        let mut remote_caps = BTreeMap::new();
        let mut remote_ledgers = BTreeMap::new();
        let mut remote_tombstones = BTreeMap::new();
        let mut remote_routing_policy: Option<String> = None;
        let mut remote_supports_capsules = false;
        for (key, value) in remote_merged {
            if key == ROUTING_POLICY_SYNC_KEY {
                remote_routing_policy = Some(value);
            } else if let Some(ledger_name) = key.strip_prefix("__capsule_ledger__/") {
                let canonical_name = normalize_capsule_ledger_sync_filename(ledger_name)?;
                insert_incoming_ledger_lww(&mut remote_ledgers, canonical_name, value)?;
            } else if let Some(cap_name) = key.strip_prefix(CAPSULE_SYNC_PREFIX) {
                remote_supports_capsules = true;
                if cap_name == ".manifest" {
                    remote_tombstones = decode_capsule_sync_manifest(&value);
                } else if crate::engine::capsules::is_safe_capsule_filename(cap_name) {
                    remote_caps.insert(cap_name.to_owned(), value);
                }
            } else {
                remote_md.insert(key, value);
            }
        }
        let final_map = merge_markdown_map_locked(root, &remote_md)?;
        if remote_supports_capsules {
            let _ = crate::engine::capsules::merge_capsule_map_with_tombstones_locked(
                &cap_root,
                &remote_caps,
                &remote_tombstones,
            )?;
        }
        if !remote_ledgers.is_empty() {
            let _ = crate::engine::capsules::merge_capsule_ledger_map_locked(
                &cap_root,
                &remote_ledgers,
            )?;
        }
        if let Some(ref raw_policy) = remote_routing_policy {
            let _ = crate::engine::routing_policy::merge_policy_lww_in_dir(&policy_dir, raw_policy);
        }
        let entries_total = count_active_entries_in_map(&final_map);
        return Ok(SyncReport {
            peer: peer.to_owned(),
            files_merged: final_map.len(),
            entries_total,
            pushed_to_peer: true,
        });
    }

    let stderr = String::from_utf8_lossy(&out.stderr).trim().to_owned();
    if should_fallback_to_legacy_python(out.status.code(), &stderr) {
        return sync_with_peer_legacy_python(root, peer);
    }

    Err(format!("MEMORY_SYNC_REMOTE_MERGE_FAILED:{stderr}"))
}

fn count_active_entries_in_map(map: &BTreeMap<String, String>) -> usize {
    let mut total = 0usize;
    for (rel, content) in map {
        if is_archive_rel_path(rel) {
            continue;
        }
        let (project, bucket) = infer_project_bucket_from_rel(rel);
        let (_, entries) = parse_markdown_document(content, &project, &bucket);
        total += entries.iter().filter(|e| !e.deleted).count();
    }
    total
}

fn sync_with_peer_legacy_python(root: &Path, peer: &str) -> Result<SyncReport> {
    let pull_script = r#"python3 -c 'import json, os
root = os.environ.get("LOOP_MEMORY_DIR") or os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "loop", "memory")
out = {}
if os.path.isdir(root):
    for dirpath, _, filenames in os.walk(root):
        for name in filenames:
            if not name.endswith(".md"):
                continue
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            try:
                with open(full, "r", encoding="utf-8", errors="replace") as f:
                    out[rel] = f.read()
            except OSError:
                pass
print(json.dumps(out, ensure_ascii=False))'"#;

    let pull = Command::new("/usr/bin/ssh")
        .args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            "-T",
            peer,
            pull_script,
        ])
        .output()
        .map_err(|e| format!("MEMORY_SYNC_SSH_EXEC:{e}"))?;
    if !pull.status.success() {
        let err = String::from_utf8_lossy(&pull.stderr).trim().to_owned();
        return Err(format!("MEMORY_SYNC_PULL_FAILED:{err}"));
    }

    let remote_map: BTreeMap<String, String> =
        serde_json::from_slice(&pull.stdout).map_err(|e| format!("MEMORY_SYNC_PULL_DECODE:{e}"))?;

    let merged_map = merge_markdown_map_locked(root, &remote_map)?;
    let entries_total = count_active_entries_in_map(&merged_map);

    let push_script = r#"python3 -c 'import json, os, sys
root = os.environ.get("LOOP_MEMORY_DIR") or os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "loop", "memory")
payload = json.loads(sys.stdin.read() or "{}")
os.makedirs(root, exist_ok=True)
for rel, content in payload.items():
    if ".." in rel or rel.startswith("/"):
        continue
    dest = os.path.join(root, rel)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    tmp = dest + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(content)
    os.replace(tmp, dest)
print("OK")'"#;

    let payload = serde_json::to_vec(&merged_map).map_err(|e| format!("MEMORY_SYNC_ENCODE:{e}"))?;
    let mut child = Command::new("/usr/bin/ssh")
        .args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            "-T",
            peer,
            push_script,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("MEMORY_SYNC_PUSH_SPAWN:{e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(&payload);
    }
    let push_out = child
        .wait_with_output()
        .map_err(|e| format!("MEMORY_SYNC_PUSH_WAIT:{e}"))?;

    Ok(SyncReport {
        peer: peer.to_owned(),
        files_merged: merged_map.len(),
        entries_total,
        pushed_to_peer: push_out.status.success(),
    })
}

/// Non-blocking background distillation + optional peer sync triggered after a task completes.
pub fn spawn_background_distill(
    host: String,
    project: String,
    task_ref: String,
    prompt: String,
    result_text: String,
) {
    if cfg!(test) {
        return;
    }
    if result_text.trim().chars().count() < 80 {
        return;
    }
    std::thread::spawn(move || {
        let config = SupervisorConfig::load();
        let root = memory_root();
        let host_label = if host.trim().is_empty() {
            detect_host_label()
        } else {
            normalize_host_label(&host).unwrap_or_else(|| host.trim().to_owned())
        };
        let proj_opt = (!project.trim().is_empty()
            && !project.eq_ignore_ascii_case(&host)
            && !project.eq_ignore_ascii_case(&host_label))
        .then_some(project.as_str());
        if let Ok(entries) = distill_task_completion(
            &config,
            &root,
            &host_label,
            proj_opt,
            &task_ref,
            &prompt,
            &result_text,
        ) && !entries.is_empty()
            && let Some(peer) = default_sync_peer()
        {
            let _ = sync_with_peer(&root, &peer);
        }
    });
}

/// Sanitize a model-generated task title into a single crisp line suitable for
/// Loop's sidebar and tab bar.
pub fn sanitize_generated_title(raw: &str) -> Option<String> {
    sanitize_generated_title_for_project(raw, None)
}

/// Same as `sanitize_generated_title`, additionally stripping any redundant
/// leading project/repo prefix (such as `orion-microfm「...」` or `orion-microfm: `).
pub fn sanitize_generated_title_for_project(raw: &str, project: Option<&str>) -> Option<String> {
    let first_line = raw
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.starts_with("```"))?;
    let trim_wrappers = |text: &str| -> String {
        text.trim_matches(|c: char| {
            c.is_whitespace()
                || matches!(
                    c,
                    '"' | '\''
                        | '`'
                        | '“'
                        | '”'
                        | '‘'
                        | '’'
                        | '《'
                        | '》'
                        | '【'
                        | '】'
                        | '「'
                        | '」'
                )
        })
        .to_owned()
    };
    let mut s = trim_wrappers(
        first_line
            .trim_start_matches(|c: char| {
                c.is_whitespace() || matches!(c, '#' | '*' | '-' | '>' | '`')
            })
            .trim(),
    );
    for prefix in [
        "标题：",
        "标题:",
        "Title:",
        "title:",
        "任务：",
        "任务:",
        "Task:",
        "task:",
    ] {
        if let Some(rest) = s.strip_prefix(prefix) {
            s = trim_wrappers(rest.trim());
            break;
        }
    }
    // Strip `<project>「<core>」` or `<slug>「<core>` wrapper.
    if let Some(open_idx) = s.find('「') {
        let before = s[..open_idx].trim();
        let after = &s[open_idx + '「'.len_utf8()..];
        if !before.is_empty() && before.chars().count() <= 28 && !before.contains(' ') {
            let inner = after.split('」').next().unwrap_or(after).trim();
            if inner.chars().count() >= 2 {
                s = inner.to_owned();
            }
        }
    }
    // Strip explicit project name prefix when followed by separator.
    if let Some(proj) = project.map(str::trim).filter(|p| !p.is_empty()) {
        let lower_s = s.to_ascii_lowercase();
        let mut variants = vec![proj.to_ascii_lowercase()];
        let spaced = proj.replace(['-', '_'], " ").to_ascii_lowercase();
        if spaced != variants[0] {
            variants.push(spaced);
        }
        for variant in variants {
            if let Some(after_proj) = lower_s.strip_prefix(&variant) {
                let rest_raw = &s[s.len() - after_proj.len()..];
                let sep_trimmed = rest_raw.trim_start_matches(|c: char| {
                    c.is_whitespace()
                        || matches!(c, ':' | '：' | '-' | '—' | '·' | '/' | '「' | '【')
                });
                if sep_trimmed.len() < rest_raw.len() && sep_trimmed.chars().count() >= 2 {
                    s = trim_wrappers(sep_trimmed);
                    break;
                }
            }
        }
    }
    let trimmed = s.split_whitespace().collect::<Vec<_>>().join(" ");
    let clipped: String = trimmed.chars().take(32).collect();
    let final_title = clipped.trim().to_owned();
    if final_title.chars().count() < 2 {
        return None;
    }
    let lower = final_title.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "untitled" | "untitled task" | "new task" | "task" | "任务"
    ) {
        return None;
    }
    Some(final_title)
}

/// Summarize an untitled task prompt into a concise semantic title using
/// System 2 (OpenCode Go DeepSeek Flash, zero AGY quota cost).
pub fn generate_task_title(
    config: &SupervisorConfig,
    project: Option<&str>,
    task_ref: &str,
    prompt: &str,
) -> Result<Option<String>> {
    let clean_prompt = strip_injected_memory_prefix(prompt).trim();
    if clean_prompt.is_empty() {
        return Ok(None);
    }
    let Some(api_key) = config
        .opencode_go_api_key
        .as_deref()
        .filter(|k| !k.trim().is_empty())
    else {
        return Ok(None);
    };
    let client =
        OpenCodeGoClient::new(api_key.to_owned()).with_model(config.opencode_model.clone());
    let sys = "You summarize an engineering or quant research task prompt into ONE ultra-concise sidebar title.\n\
        Rules:\n\
        - Output ONLY the title text on a single line (no quotes, no markdown, no '「」' brackets, no prefixes like '标题：' or 'Task:').\n\
        - Keep it 6 to 16 characters in the prompt's primary language (Chinese or English).\n\
        - NEVER include the project/repo name prefix (the sidebar already shows the project).\n\
        - Capture only the sharpest core topic (e.g. 'Stage 4 零分配 Rust AVX2', '弹层毛玻璃统一', 'Fix tmux leak').\n\
        - NEVER start with hostnames, paths, or polite openers like '请在 workstation-p620', '你是', '请帮我'.";
    let user = format!(
        "[Prompt]\n{}",
        clean_prompt.chars().take(1800).collect::<String>()
    );
    let session_id = format!("loop-title-{task_ref}");
    let completion = client.chat(
        &session_id,
        &[ChatMessage::system(sys), ChatMessage::user(user)],
        &[],
        Some(64),
    )?;
    let raw = completion.content.unwrap_or_default();
    Ok(sanitize_generated_title_for_project(&raw, project))
}

/// Non-blocking background title generation triggered by `loop-engine` when
/// claiming an untitled root task. Zero submit latency and zero AGY cost.
pub fn spawn_background_title_generation(
    store: std::sync::Arc<crate::engine::Store>,
    task_ref: String,
    project: String,
    prompt: String,
) {
    if cfg!(test) {
        return;
    }
    std::thread::spawn(move || {
        let config = SupervisorConfig::load();
        let proj_opt = (!project.trim().is_empty()).then_some(project.as_str());
        if let Ok(Some(title)) = generate_task_title(&config, proj_opt, &task_ref, &prompt) {
            let _ = store.update_task_title(&task_ref, &title);
        }
    });
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct DistilledItem {
    pub bucket: String,
    #[serde(default = "default_project_scope")]
    pub scope: String,
    #[serde(default)]
    pub tier: Option<String>,
    pub text: String,
    #[serde(default)]
    pub summary: Option<String>,
    #[serde(default)]
    pub paths: Vec<String>,
    #[serde(default)]
    pub supersedes_ids: Vec<String>,
}

fn default_project_scope() -> String {
    "project".to_owned()
}

fn parse_distilled_items(raw: &str) -> Vec<DistilledItem> {
    let trimmed = raw.trim();
    let candidate = if let (Some(start), Some(end)) = (trimmed.find('['), trimmed.rfind(']'))
        && start <= end
    {
        &trimmed[start..=end]
    } else {
        trimmed
    };
    let Ok(items) = serde_json::from_str::<Vec<DistilledItem>>(candidate) else {
        return Vec::new();
    };
    items
        .into_iter()
        .filter(|i| resolve_bucket(&i.bucket).is_ok() && !normalize_entry_text(&i.text).is_empty())
        .collect()
}

fn normalize_entry_text(raw: &str) -> String {
    raw.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(360)
        .collect()
}

fn normalize_entry_summary(raw: &str) -> Option<String> {
    let clean: String = raw
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .replace("-->", "")
        .chars()
        .take(MAX_ENTRY_SUMMARY_CHARS)
        .collect();
    let trimmed = clean.trim().to_owned();
    (!trimmed.is_empty()).then_some(trimmed)
}

fn default_header(project: &str, bucket: &str, archived: bool) -> String {
    let kind = if bucket == "research" {
        "Research Memory"
    } else {
        "Decisions & Pitfalls"
    };
    let suffix = if archived { " (Archive)" } else { "" };
    format!("# Loop {kind} · {project}{suffix}\n")
}

fn parse_markdown_document(raw: &str, project: &str, bucket: &str) -> (String, Vec<MemoryEntry>) {
    let mut preamble_lines: Vec<&str> = Vec::new();
    let mut entries: Vec<MemoryEntry> = Vec::new();
    let mut seen_marker = false;

    let lines: Vec<&str> = raw.lines().collect();
    let mut i = 0;
    while i < lines.len() {
        let line = lines[i];
        if let Some(meta) = parse_marker_line(line) {
            seen_marker = true;
            let mut body_lines = Vec::new();
            i += 1;
            while i < lines.len() && parse_marker_line(lines[i]).is_none() {
                if !lines[i].trim().is_empty() {
                    body_lines.push(lines[i].trim());
                }
                i += 1;
            }
            let raw_body = body_lines.join(" ");
            let text = strip_display_prefix(&raw_body);
            if !text.is_empty() || meta.deleted || meta.invalidated_at.is_some() {
                let updated_at = meta.updated_at.unwrap_or_else(|| meta.ts.clone());
                let normalized_tier = normalize_entry_tier(meta.tier.as_deref(), &text);
                entries.push(MemoryEntry {
                    id: meta.id,
                    timestamp: meta.ts,
                    updated_at,
                    host: meta.host,
                    project: project.to_owned(),
                    bucket: bucket.to_owned(),
                    task_ref: meta.task,
                    text,
                    deleted: meta.deleted,
                    summary: meta.summary,
                    paths: meta.paths,
                    utility: meta.utility,
                    exposures: meta.exposures,
                    expansions: meta.expansions,
                    invalidated_at: meta.invalidated_at,
                    superseded_by: meta.superseded_by,
                    tier: normalized_tier,
                });
            }
        } else {
            if !seen_marker {
                preamble_lines.push(line);
            }
            i += 1;
        }
    }

    let preamble = preamble_lines.join("\n").trim_end().to_owned();
    (preamble, entries)
}

struct MarkerMeta {
    id: String,
    ts: String,
    updated_at: Option<String>,
    host: String,
    task: Option<String>,
    deleted: bool,
    summary: Option<String>,
    paths: Vec<String>,
    utility: i32,
    exposures: u32,
    expansions: u32,
    invalidated_at: Option<String>,
    superseded_by: Option<String>,
    tier: Option<String>,
}

fn tokenize_marker_kv(inner: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let chars: Vec<char> = inner.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        while i < chars.len() && chars[i].is_whitespace() {
            i += 1;
        }
        if i >= chars.len() {
            break;
        }
        let key_start = i;
        while i < chars.len() && chars[i] != '=' && !chars[i].is_whitespace() {
            i += 1;
        }
        if i >= chars.len() || chars[i] != '=' {
            while i < chars.len() && !chars[i].is_whitespace() {
                i += 1;
            }
            continue;
        }
        let key: String = chars[key_start..i].iter().collect();
        i += 1; // skip '='
        let mut val = String::new();
        if i < chars.len() && chars[i] == '"' {
            i += 1;
            while i < chars.len() {
                if chars[i] == '\\' && i + 1 < chars.len() {
                    i += 1;
                    val.push(chars[i]);
                    i += 1;
                } else if chars[i] == '"' {
                    i += 1;
                    break;
                } else {
                    val.push(chars[i]);
                    i += 1;
                }
            }
        } else {
            let val_start = i;
            while i < chars.len() && !chars[i].is_whitespace() {
                i += 1;
            }
            val = chars[val_start..i].iter().collect();
        }
        if !key.is_empty() {
            out.push((key, val));
        }
    }
    out
}

fn escape_marker_quoted(raw: &str) -> String {
    raw.replace("--", "—")
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
}

fn parse_marker_line(line: &str) -> Option<MarkerMeta> {
    let trimmed = line.trim();
    let inner = trimmed
        .strip_prefix("<!-- loop-mem:")?
        .strip_suffix("-->")?
        .trim();
    let mut id = String::new();
    let mut ts = String::new();
    let mut updated_at = None;
    let mut host = "local".to_owned();
    let mut task = None;
    let mut deleted = false;
    let mut summary = None;
    let mut paths = Vec::new();
    let mut utility = 0i32;
    let mut exposures = 0u32;
    let mut expansions = 0u32;
    let mut invalidated_at = None;
    let mut superseded_by = None;
    let mut tier = None;

    for (k, v) in tokenize_marker_kv(inner) {
        match k.as_str() {
            "id" => id = v,
            "ts" => ts = v,
            "updated_at" if !v.is_empty() && v != "-" => updated_at = Some(v),
            "host" => host = v,
            "task" if !v.is_empty() && v != "-" => task = Some(v),
            "deleted" => deleted = matches!(v.as_str(), "1" | "true" | "yes"),
            "summary" => summary = normalize_entry_summary(&v),
            "paths" if !v.is_empty() => {
                paths = crate::engine::capsules::normalize_path_globs(
                    v.split(',').map(str::to_owned).collect(),
                );
            }
            "utility" => utility = v.parse::<i32>().unwrap_or(0).clamp(-10, 50),
            "exposures" => exposures = v.parse::<u32>().unwrap_or(0),
            "expansions" => expansions = v.parse::<u32>().unwrap_or(0),
            "invalidated_at" if !v.is_empty() && v != "-" => invalidated_at = Some(v),
            "superseded_by" if !v.is_empty() && v != "-" => superseded_by = Some(v),
            "tier" if !v.is_empty() && v != "-" => tier = Some(v),
            _ => {}
        }
    }
    if id.is_empty() {
        return None;
    }
    if ts.is_empty()
        && let Some(ref u) = updated_at
    {
        ts = u.clone();
    }
    Some(MarkerMeta {
        id,
        ts,
        updated_at,
        host,
        task,
        deleted,
        summary,
        paths,
        utility,
        exposures,
        expansions,
        invalidated_at,
        superseded_by,
        tier,
    })
}

fn strip_display_prefix(line: &str) -> String {
    let s = line.trim().trim_start_matches('-').trim();
    if let Some(rest) = s.strip_prefix("**[")
        && let Some((_, after)) = rest.split_once("]**")
    {
        return after.trim().to_owned();
    }
    s.to_owned()
}

fn format_markdown_document(preamble: &str, entries: &[MemoryEntry]) -> String {
    let mut out = String::new();
    let clean_pre = preamble.trim_end();
    if !clean_pre.is_empty() {
        out.push_str(clean_pre);
        out.push_str("\n\n");
    }
    for entry in entries {
        let day = entry.timestamp.get(..10).unwrap_or("unknown");
        let task_part = entry.task_ref.as_deref().unwrap_or("-");
        let updated_part = entry.effective_updated_at();
        let mut extras = String::new();
        if entry.deleted {
            extras.push_str(" deleted=1");
        }
        if entry.is_episodic() {
            extras.push_str(" tier=episodic");
        }
        if let Some(ref sum) = entry.summary
            && !sum.trim().is_empty()
        {
            extras.push_str(&format!(
                " summary=\"{}\"",
                escape_marker_quoted(sum.trim())
            ));
        }
        if !entry.paths.is_empty() {
            extras.push_str(&format!(
                " paths=\"{}\"",
                escape_marker_quoted(&entry.paths.join(","))
            ));
        }
        if entry.utility != 0 {
            extras.push_str(&format!(" utility={}", entry.utility));
        }
        if entry.exposures > 0 {
            extras.push_str(&format!(" exposures={}", entry.exposures));
        }
        if entry.expansions > 0 {
            extras.push_str(&format!(" expansions={}", entry.expansions));
        }
        if let Some(ref inv) = entry.invalidated_at
            && !inv.trim().is_empty()
        {
            extras.push_str(&format!(" invalidated_at={}", inv.trim()));
        }
        if let Some(ref sup) = entry.superseded_by
            && !sup.trim().is_empty()
        {
            extras.push_str(&format!(
                " superseded_by=\"{}\"",
                escape_marker_quoted(sup.trim())
            ));
        }
        out.push_str(&format!(
            "<!-- loop-mem:id={} ts={} updated_at={} host={} task={} bucket={}{} -->\n",
            entry.id, entry.timestamp, updated_part, entry.host, task_part, entry.bucket, extras
        ));
        out.push_str(&format!(
            "- **[{day} · {}]** {}\n\n",
            entry.host, entry.text
        ));
    }
    out
}

fn relevance_score_with_context(
    entry: &MemoryEntry,
    project: Option<&str>,
    query_tokens: &[String],
    workspace: Option<&Path>,
    raw_query: &str,
) -> i64 {
    relevance_score_with_context_at(
        entry,
        project,
        query_tokens,
        workspace,
        raw_query,
        DateTime::<Utc>::from(std::time::SystemTime::now()),
    )
}

fn relevance_score_with_context_at(
    entry: &MemoryEntry,
    project: Option<&str>,
    query_tokens: &[String],
    workspace: Option<&Path>,
    raw_query: &str,
    now_dt: DateTime<Utc>,
) -> i64 {
    let mut score = 0i64;
    if let Some(proj) = project.map(sanitize_project)
        && entry.project.eq_ignore_ascii_case(&proj)
    {
        score += 20;
    }
    if !query_tokens.is_empty() {
        let hay = match entry.summary.as_deref() {
            Some(s) => format!("{s} {}", entry.text).to_ascii_lowercase(),
            None => entry.text.to_ascii_lowercase(),
        };
        let hits = query_tokens
            .iter()
            .filter(|t| hay.contains(t.as_str()))
            .count() as i64;
        score += hits * 15;
    }
    if !entry.paths.is_empty() && (!raw_query.trim().is_empty() || workspace.is_some()) {
        if crate::engine::capsules::any_path_glob_matches(&entry.paths, workspace, raw_query) {
            score += 32;
        } else {
            score -= 12;
        }
    }
    score += i64::from(entry.utility.clamp(-10, 50)) * 6;
    if entry.exposures >= UNEXPANDED_EXPOSURE_DECAY_THRESHOLD
        && entry.expansions == 0
        && !entry.is_falsified()
    {
        score -= 18;
    }
    if !entry.is_falsified()
        && let Ok(updated_dt) = DateTime::parse_from_rfc3339(entry.effective_updated_at())
    {
        let age_days = now_dt
            .signed_duration_since(updated_dt.with_timezone(&Utc))
            .num_days()
            .max(0);
        if entry.is_episodic() || entry.bucket == "research" {
            if age_days > 3 {
                score -= ((age_days - 3) * 2).min(28);
            }
        } else if entry.bucket == "decisions"
            && entry.utility <= 0
            && entry.expansions == 0
            && age_days > 21
        {
            score -= ((age_days - 21) / 2).max(1).min(12);
        }
    }
    score
}

fn collect_local_markdown(root: &Path) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    collect_md_recursive(root, root, &mut out);
    out
}

fn collect_md_recursive(base: &Path, dir: &Path, out: &mut BTreeMap<String, String>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_md_recursive(base, &path, out);
        } else if path.extension().and_then(|e| e.to_str()) == Some("md")
            && let Ok(rel) = path.strip_prefix(base)
            && let Ok(content) = fs::read_to_string(&path)
        {
            let rel_norm = rel.to_string_lossy().replace('\\', "/");
            if is_safe_rel_markdown_path(&rel_norm) {
                out.insert(rel_norm, content);
            }
        }
    }
}

fn infer_project_bucket_from_rel(rel: &str) -> (String, String) {
    let parts: Vec<&str> = rel.split('/').collect();
    let bucket = parts
        .last()
        .and_then(|name| name.strip_suffix(".md"))
        .and_then(|b| resolve_bucket(b).ok())
        .unwrap_or("decisions")
        .to_owned();
    let project = if parts.len() >= 3 && parts[0] == "projects" {
        parts[1].to_owned()
    } else {
        "global".to_owned()
    };
    (project, bucket)
}

fn write_atomic(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("MEMORY_MKDIR:{e}"))?;
    }
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("memory.md");
    let tmp_name = format!(".{file_name}.tmp.{}.{seq}", std::process::id());
    let tmp = path.with_file_name(tmp_name);
    fs::write(&tmp, content).map_err(|e| format!("MEMORY_WRITE:{e}"))?;
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("MEMORY_RENAME:{e}")
    })?;
    Ok(())
}

/// Build a JSON summary of available memory files and active entries for MCP `loop_memory_read`.
pub fn read_summary_json(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    limit: usize,
) -> Value {
    read_summary_json_with_options(root, project, bucket, query, limit, false)
}

/// Build a JSON summary of memory entries, optionally including `deleted=1` tombstones for UI inspection/restore.
pub fn read_summary_json_with_options(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    limit: usize,
    include_deleted: bool,
) -> Value {
    read_summary_json_with_full_options(
        root,
        project,
        bucket,
        query,
        limit,
        include_deleted,
        include_deleted,
    )
}

/// Build a JSON summary of memory entries with independent control over `include_deleted` and
/// bi-temporally invalidated (`include_invalidated`) records.
pub fn read_summary_json_with_full_options(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    limit: usize,
    include_deleted: bool,
    include_invalidated: bool,
) -> Value {
    let entries = read_entries_with_full_options(
        root,
        project,
        bucket,
        query,
        limit,
        include_deleted,
        include_invalidated,
    );
    json!({
        "memory_root": root.to_string_lossy(),
        "project": project,
        "bucket": bucket,
        "include_deleted": include_deleted,
        "include_invalidated": include_invalidated,
        "count": entries.len(),
        "entries": entries,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Barrier};

    #[test]
    fn append_read_and_inject_prompt_memory() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();

        append_entry(
            root,
            Some("orion-hft"),
            "research",
            "p620",
            Some("tsk_1"),
            "leadmm 滑点参数在 0.8bps 以上样本外显著衰减，不要继续扩大挂单偏离",
        )
        .unwrap();
        append_entry(
            root,
            Some("orion-hft"),
            "decisions",
            "imac",
            Some("tsk_2"),
            "replay-engine 编译前需先运行 cargo check --workspace 验证特征一致性",
        )
        .unwrap();
        append_entry(
            root,
            None,
            "decisions",
            "imac",
            None,
            "Loop UI 严禁出现多余副标题，保持 Linear 扁平风",
        )
        .unwrap();

        let entries = read_entries(root, Some("orion-hft"), None, Some("leadmm 滑点"), 10);
        assert_eq!(entries.len(), 3);
        assert!(entries[0].text.contains("leadmm"));

        let prompt =
            inject_memory_into_prompt(root, Some("orion-hft"), "优化 leadmm 滑点模型", 2000);
        assert!(prompt.contains("[Loop Shared Memory"));
        assert!(prompt.contains("leadmm"));
        assert!(prompt.contains("[User Task]"));
    }

    #[test]
    fn conflict_free_merge_combines_imac_and_p620_entries() {
        let dir_a = tempfile::tempdir().unwrap();
        let dir_b = tempfile::tempdir().unwrap();

        append_entry(
            dir_a.path(),
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_a"),
            "iMac 决策：模型选择器新增 Auto (JEV) 路由",
        )
        .unwrap();
        append_entry(
            dir_b.path(),
            Some("loop"),
            "decisions",
            "p620",
            Some("tsk_b"),
            "P620 决策：AGY Carbon 用于 L3 疑难根因定位",
        )
        .unwrap();

        let a_md =
            fs::read_to_string(memory_file_path(dir_a.path(), Some("loop"), "decisions")).unwrap();
        let b_md =
            fs::read_to_string(memory_file_path(dir_b.path(), Some("loop"), "decisions")).unwrap();

        let merged = merge_markdown_documents(&a_md, &b_md, "loop", "decisions");
        let (_, entries) = parse_markdown_document(&merged, "loop", "decisions");
        assert_eq!(entries.len(), 2);
        assert!(entries.iter().any(|e| e.host == "imac"));
        assert!(entries.iter().any(|e| e.host == "p620"));
    }

    #[test]
    fn parses_distilled_json_even_with_fences() {
        let sample = "```json\n[{\"bucket\":\"decisions\",\"scope\":\"project\",\"text\":\"Use Carbon for L3 bugs\"}]\n```";
        let parsed = parse_distilled_items(sample);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].bucket, "decisions");
        assert_eq!(parsed[0].text, "Use Carbon for L3 bugs");
    }

    #[test]
    fn detect_host_label_prioritizes_env_and_normalizes_three_nodes() {
        // Explicit LOOP_NODE_NAME takes precedence over any system hostname.
        assert_eq!(
            resolve_host_label(Some("air"), Some("workstation-p620")),
            "air"
        );
        assert_eq!(
            resolve_host_label(Some("  Pvxlabs-MacBook-Air.local "), Some("iMac.local")),
            "air"
        );
        assert_eq!(
            resolve_host_label(Some("IMAC"), Some("workstation-p620")),
            "imac"
        );
        assert_eq!(
            resolve_host_label(Some("P620"), Some("MacBook-Air.local")),
            "p620"
        );

        // Blank LOOP_NODE_NAME falls back to hostname normalization across air / imac / p620.
        assert_eq!(resolve_host_label(None, Some("MacBook-Air.local")), "air");
        assert_eq!(resolve_host_label(Some("   "), Some("tins-mba.lan")), "air");
        assert_eq!(resolve_host_label(None, Some("Pvxlabs-iMac.local")), "imac");
        assert_eq!(resolve_host_label(None, Some("workstation-p620")), "p620");
        assert_eq!(
            resolve_host_label(None, Some("thinkstation-linux.local")),
            "p620"
        );
    }

    #[test]
    fn legacy_marker_falls_back_updated_at_to_timestamp_and_tombstone_never_resurrects() {
        let legacy_imac_md = "\
# Loop Decisions & Pitfalls · loop

<!-- loop-mem:id=deadbeef1234 ts=2026-12-09T10:00:00.000Z host=imac task=tsk_old bucket=decisions -->
- **[2026-12-09 · imac]** 旧版条目没有 updated_at 字段
";
        let (_, parsed_legacy) = parse_markdown_document(legacy_imac_md, "loop", "decisions");
        assert_eq!(parsed_legacy.len(), 1);
        assert_eq!(parsed_legacy[0].updated_at, "2026-12-09T10:00:00.000Z");
        assert!(!parsed_legacy[0].deleted);

        // Air loads the legacy file, deletes the entry, and merges back with iMac's un-deleted copy
        // and P620's legacy copy: the tombstone MUST win and never resurrect.
        let air_dir = tempfile::tempdir().unwrap();
        let air_file = memory_file_path(air_dir.path(), Some("loop"), "decisions");
        write_atomic(&air_file, legacy_imac_md).unwrap();

        let deleted = delete_entry(air_dir.path(), "deadbeef1234").unwrap();
        assert!(deleted.deleted);
        assert!(deleted.updated_at.as_str() > "2026-12-09T10:00:00.000Z");

        // Default read and prompt rendering hide tombstones.
        assert!(read_entries(air_dir.path(), Some("loop"), None, None, 10).is_empty());
        assert!(render_prompt_context(air_dir.path(), Some("loop"), "旧版条目", 3200).is_none());
        // UI `include_deleted` query sees the tombstone for inspection/restore.
        let with_deleted =
            read_entries_with_options(air_dir.path(), Some("loop"), None, None, 10, true);
        assert_eq!(with_deleted.len(), 1);
        assert!(with_deleted[0].deleted);

        let air_md = fs::read_to_string(&air_file).unwrap();
        // Merge in both directions against legacy un-deleted Markdown to prove commutativity.
        let merged_ab = merge_markdown_documents(legacy_imac_md, &air_md, "loop", "decisions");
        let merged_ba = merge_markdown_documents(&air_md, legacy_imac_md, "loop", "decisions");
        assert_eq!(merged_ab, merged_ba);

        let p620_dir = tempfile::tempdir().unwrap();
        write_atomic(
            &memory_file_path(p620_dir.path(), Some("loop"), "decisions"),
            &merged_ab,
        )
        .unwrap();
        assert!(read_entries(p620_dir.path(), Some("loop"), None, None, 10).is_empty());

        // Even on an exact timestamp tie, (updated_at, deleted) keeps deleted=1 winning.
        let tied_tombstone_md = "\
# Loop Decisions & Pitfalls · loop

<!-- loop-mem:id=deadbeef1234 ts=2026-12-09T10:00:00.000Z updated_at=2026-12-09T10:00:00.000Z host=air task=tsk_old bucket=decisions deleted=1 -->
- **[2026-12-09 · air]** 旧版条目没有 updated_at 字段
";
        let tie_merged =
            merge_markdown_documents(legacy_imac_md, tied_tombstone_md, "loop", "decisions");
        let (_, tie_entries) = parse_markdown_document(&tie_merged, "loop", "decisions");
        assert_eq!(tie_entries.len(), 1);
        assert!(tie_entries[0].deleted);
    }

    #[test]
    fn restore_and_lww_edit_converge_across_peers() {
        let hub = tempfile::tempdir().unwrap();
        let imac = tempfile::tempdir().unwrap();
        let air = tempfile::tempdir().unwrap();

        let created = append_entry(
            imac.path(),
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_10"),
            "初始记忆：SSH 超时设为 3 秒",
        )
        .unwrap();

        // Sync iMac -> Hub -> Air
        let hub_after_create =
            merge_markdown_map_locked(hub.path(), &collect_local_markdown(imac.path())).unwrap();
        merge_markdown_map_locked(air.path(), &hub_after_create).unwrap();

        // Air deletes the entry and syncs to Hub
        let tomb = delete_entry(air.path(), &created.id).unwrap();
        assert!(tomb.deleted);
        let hub_after_del =
            merge_markdown_map_locked(hub.path(), &collect_local_markdown(air.path())).unwrap();
        merge_markdown_map_locked(imac.path(), &hub_after_del).unwrap();
        assert!(read_entries(imac.path(), Some("loop"), None, None, 10).is_empty());

        // iMac restores the deleted entry, then edits it for accuracy; both propagate via LWW.
        let restored = restore_entry(imac.path(), &created.id).unwrap();
        assert!(!restored.deleted);
        assert!(restored.updated_at > tomb.updated_at);

        let edited = update_entry(
            imac.path(),
            &created.id,
            "纠偏后记忆：SSH ConnectTimeout 统一设为 5 秒",
            Some("imac"),
        )
        .unwrap();
        assert_eq!(edited.id, created.id);
        assert!(edited.updated_at > restored.updated_at);

        // Air still has the older tombstone locally when iMac & Air both sync through Hub.
        let hub_after_edit =
            merge_markdown_map_locked(hub.path(), &collect_local_markdown(imac.path())).unwrap();
        let final_for_air =
            merge_markdown_map_locked(hub.path(), &collect_local_markdown(air.path())).unwrap();
        merge_markdown_map_locked(air.path(), &final_for_air).unwrap();
        let _ = hub_after_edit;

        for node_root in [hub.path(), imac.path(), air.path()] {
            let active = read_entries(node_root, Some("loop"), None, None, 10);
            assert_eq!(active.len(), 1);
            assert_eq!(active[0].id, created.id);
            assert!(!active[0].deleted);
            assert_eq!(
                active[0].text,
                "纠偏后记忆：SSH ConnectTimeout 统一设为 5 秒"
            );
        }
    }

    #[test]
    fn three_node_concurrent_hub_merge_loses_zero_updates() {
        let hub = tempfile::tempdir().unwrap();
        let imac = tempfile::tempdir().unwrap();
        let air = tempfile::tempdir().unwrap();

        // Seed P620 Hub directly with local entries while iMac and Air prepare concurrent batches.
        for idx in 0..8 {
            append_entry(
                hub.path(),
                Some("loop"),
                "decisions",
                "p620",
                None,
                &format!("P620 并发写入决策 #{idx}"),
            )
            .unwrap();
            append_entry(
                imac.path(),
                Some("loop"),
                "decisions",
                "imac",
                None,
                &format!("iMac 并发写入决策 #{idx}"),
            )
            .unwrap();
            append_entry(
                air.path(),
                Some("loop"),
                "decisions",
                "air",
                None,
                &format!("Air 并发写入决策 #{idx}"),
            )
            .unwrap();
            append_entry(
                air.path(),
                Some("orion-hft"),
                "research",
                "air",
                None,
                &format!("Air 量化研究记录 #{idx}"),
            )
            .unwrap();
        }

        let imac_payload = serde_json::to_string(&collect_local_markdown(imac.path())).unwrap();
        let air_payload = serde_json::to_string(&collect_local_markdown(air.path())).unwrap();
        let hub_path = hub.path().to_path_buf();

        let barrier = Arc::new(Barrier::new(3));
        let h1 = {
            let b = barrier.clone();
            let root = hub_path.clone();
            let payload = imac_payload.clone();
            std::thread::spawn(move || {
                b.wait();
                merge_markdown_stdin_json(&root, &payload).unwrap()
            })
        };
        let h2 = {
            let b = barrier.clone();
            let root = hub_path.clone();
            let payload = air_payload.clone();
            std::thread::spawn(move || {
                b.wait();
                merge_markdown_stdin_json(&root, &payload).unwrap()
            })
        };
        let h3 = {
            let b = barrier.clone();
            let root = hub_path.clone();
            std::thread::spawn(move || {
                b.wait();
                for idx in 8..12 {
                    append_entry(
                        &root,
                        Some("loop"),
                        "decisions",
                        "p620",
                        None,
                        &format!("P620 并发写入决策 #{idx}"),
                    )
                    .unwrap();
                }
            })
        };

        let _out1 = h1.join().unwrap();
        let _out2 = h2.join().unwrap();
        h3.join().unwrap();

        // One final convergence round gives iMac & Air the complete union from P620 Hub.
        let converged_imac: BTreeMap<String, String> = serde_json::from_str(
            &merge_markdown_stdin_json(
                &hub_path,
                &serde_json::to_string(&collect_local_markdown(imac.path())).unwrap(),
            )
            .unwrap(),
        )
        .unwrap();
        merge_markdown_map_locked(imac.path(), &converged_imac).unwrap();

        let converged_air: BTreeMap<String, String> = serde_json::from_str(
            &merge_markdown_stdin_json(
                &hub_path,
                &serde_json::to_string(&collect_local_markdown(air.path())).unwrap(),
            )
            .unwrap(),
        )
        .unwrap();
        merge_markdown_map_locked(air.path(), &converged_air).unwrap();

        assert!(hub.path().join(".sync.lock").exists());

        // Total expected in `loop/decisions`: 12 (p620) + 8 (imac) + 8 (air) = 28,
        // plus 8 in `orion-hft/research` across all three nodes.
        for node_root in [hub.path(), imac.path(), air.path()] {
            let loop_entries = read_entries(node_root, Some("loop"), Some("decisions"), None, 100);
            assert_eq!(loop_entries.len(), 28);
            assert_eq!(loop_entries.iter().filter(|e| e.host == "p620").count(), 12);
            assert_eq!(loop_entries.iter().filter(|e| e.host == "imac").count(), 8);
            assert_eq!(loop_entries.iter().filter(|e| e.host == "air").count(), 8);

            let quant_entries =
                read_entries(node_root, Some("orion-hft"), Some("research"), None, 100);
            assert_eq!(quant_entries.len(), 8);
        }
    }

    #[test]
    fn render_prompt_preview_reports_exact_truncation_and_excludes_deleted() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();

        let e1 = append_entry(
            root,
            Some("loop"),
            "decisions",
            "p620",
            None,
            "第一条记忆：P620 Hub 使用 flock 保证三端合并原子性",
        )
        .unwrap();
        let e2 = append_entry(
            root,
            Some("loop"),
            "decisions",
            "imac",
            None,
            "第二条记忆：iMac 负责 SwiftUI 渲染与交互验证",
        )
        .unwrap();
        let e3 = append_entry(
            root,
            Some("loop"),
            "research",
            "air",
            None,
            "第三条记忆：MacBook Air 移动节点通过 SSH 单趟同步",
        )
        .unwrap();
        let e_del = append_entry(
            root,
            Some("loop"),
            "decisions",
            "air",
            None,
            "第四条记忆：这条已被删除不应计入 active_count 或预览",
        )
        .unwrap();
        delete_entry(root, &e_del.id).unwrap();

        // Full budget includes all 3 active entries and 0 truncated.
        let full = render_prompt_preview(root, Some("loop"), 3200);
        assert_eq!(full["active_count"], 3);
        assert_eq!(full["max_active_entries"], MAX_ACTIVE_ENTRIES_PER_FILE);
        assert_eq!(full["truncated_count"], 0);
        assert_eq!(full["included_ids"].as_array().unwrap().len(), 3);
        assert_eq!(full["truncated_ids"].as_array().unwrap().len(), 0);
        let full_text = full["rendered_text"].as_str().unwrap();
        assert_eq!(
            full["used_chars"].as_u64().unwrap() as usize,
            full_text.chars().count()
        );
        assert!(!full_text.contains("已被删除"));

        // Tight character budget fits 1 entry (header 54 + \n + 1 line ~70 = ~125 chars)
        // and truncates the remaining 2 active entries.
        let tight_budget = 145usize;
        let truncated = render_prompt_preview(root, Some("loop"), tight_budget);
        assert_eq!(truncated["max_chars"], tight_budget);
        assert_eq!(truncated["active_count"], 3);
        let inc = truncated["included_ids"].as_array().unwrap();
        let trunc = truncated["truncated_ids"].as_array().unwrap();
        assert_eq!(inc.len(), 1);
        assert_eq!(trunc.len(), 2);
        assert_eq!(truncated["truncated_count"], 2);
        let rendered = truncated["rendered_text"].as_str().unwrap();
        let used = truncated["used_chars"].as_u64().unwrap() as usize;
        assert_eq!(used, rendered.chars().count());
        assert!(used <= tight_budget);

        let all_seen: BTreeSet<String> = inc
            .iter()
            .chain(trunc.iter())
            .map(|v| v.as_str().unwrap().to_owned())
            .collect();
        let expected: BTreeSet<String> = [e1.id, e2.id, e3.id].into_iter().collect();
        assert_eq!(all_seen, expected);

        // Ultra-small budget where zero entries fit returns empty rendered_text and 3 truncated.
        let zero_fit = render_prompt_preview(root, Some("loop"), 80);
        assert_eq!(zero_fit["rendered_text"], "");
        assert_eq!(zero_fit["used_chars"], 0);
        assert_eq!(zero_fit["truncated_count"], 3);
        assert_eq!(zero_fit["included_ids"].as_array().unwrap().len(), 0);
    }

    #[test]
    fn strip_injected_memory_prefix_extracts_user_task() {
        let wrapped = "[Loop Shared Memory — cross-host decisions & research]\n- [2026-12-10 · imac · loop/decisions] foo\n\n[User Task]\n实现 memory-backfill 子命令";
        assert_eq!(
            strip_injected_memory_prefix(wrapped),
            "实现 memory-backfill 子命令"
        );
        let inline_mention = "[Loop Shared Memory — cross-host decisions & research]\n- [2026-12-10 · p620 · loop/decisions] distill_task_completion: strip '[Loop Shared Memory][User Task]' prefix, set max_tokens=1536\n\n[Loop Runtime Capabilities]\n- Unified spine\n\n[User Task]\nLoop「彻底清除 process.title 改写导致的 MCP 幽灵取消卡片」\n\n## 目标\n修复幽灵卡";
        assert_eq!(
            strip_injected_memory_prefix(inline_mention),
            "Loop「彻底清除 process.title 改写导致的 MCP 幽灵取消卡片」\n\n## 目标\n修复幽灵卡"
        );
        let nested_upstream = "[Loop Shared Memory — cross-host decisions & research]\n- item\n\n[User Task]\n[Upstream Task Context: tsk_abc]\nstatus: COMPLETED\nresult:\ndone\n\n[Your Task]\n继续推进第二阶段";
        assert_eq!(
            strip_injected_memory_prefix(nested_upstream),
            "继续推进第二阶段"
        );
        assert_eq!(
            strip_injected_memory_prefix("普通任务提示词"),
            "普通任务提示词"
        );
    }

    #[test]
    fn backfill_filters_queries_skips_ephemeral_and_is_idempotent() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("engine.sqlite3");
        let mem_root = dir.path().join("memory");

        let conn = rusqlite::Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE tasks (
                task_ref TEXT PRIMARY KEY,
                workspace TEXT NOT NULL,
                project TEXT NOT NULL,
                title TEXT NOT NULL,
                host TEXT NOT NULL DEFAULT 'p620',
                provider TEXT NOT NULL,
                prompt TEXT NOT NULL,
                effective_prompt TEXT NOT NULL,
                state TEXT NOT NULL,
                stage TEXT NOT NULL,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                completed_at TEXT,
                result_text TEXT
            );",
        )
        .unwrap();

        let now = DateTime::<Utc>::from(std::time::SystemTime::now());
        let recent_1 =
            (now - ChronoDuration::hours(2)).to_rfc3339_opts(SecondsFormat::Millis, true);
        let recent_2 =
            (now - ChronoDuration::hours(5)).to_rfc3339_opts(SecondsFormat::Millis, true);
        let recent_3 =
            (now - ChronoDuration::hours(8)).to_rfc3339_opts(SecondsFormat::Millis, true);
        let old_ts = (now - ChronoDuration::days(30)).to_rfc3339_opts(SecondsFormat::Millis, true);
        let long_result = "实测 OOS 结论：".to_owned() + &"详细指标数据".repeat(45);
        assert!(long_result.chars().count() >= 200);

        let insert = |task_ref: &str,
                      ws: &str,
                      proj: &str,
                      state: &str,
                      ts: &str,
                      res: Option<&str>| {
            conn.execute(
                "INSERT INTO tasks (task_ref, workspace, project, title, host, provider, prompt, effective_prompt, state, stage, created_at, updated_at, completed_at, result_text)
                 VALUES (?1, ?2, ?3, ?4, 'workstation-p620', 'agy', 'prompt', 'prompt', ?5, ?5, ?6, ?6, ?6, ?7)",
                rusqlite::params![task_ref, ws, proj, task_ref, state, ts, res],
            )
            .unwrap();
        };

        insert(
            "tsk_new_orion",
            "/work/dev/orion-hft",
            "orion-hft",
            "COMPLETED",
            &recent_1,
            Some(&long_result),
        );
        insert(
            "tsk_already_done",
            "/work/dev/loop",
            "loop",
            "COMPLETED",
            &recent_2,
            Some(&long_result),
        );
        insert(
            "tsk_tmp_e2e",
            "/tmp/loop-e2e-suite",
            "loop-e2e-suite",
            "COMPLETED",
            &recent_3,
            Some(&long_result),
        );
        insert(
            "tsk_short",
            "/work/dev/loop",
            "loop",
            "COMPLETED",
            &recent_1,
            Some("short"),
        );
        insert(
            "tsk_failed",
            "/work/dev/orion-hft",
            "orion-hft",
            "FAILED",
            &recent_1,
            Some(&long_result),
        );
        insert(
            "tsk_too_old",
            "/work/dev/orion-hft",
            "orion-hft",
            "COMPLETED",
            &old_ts,
            Some(&long_result),
        );
        drop(conn);

        // Pre-populate tsk_already_done so backfill must skip it for idempotency.
        append_entry(
            &mem_root,
            Some("loop"),
            "decisions",
            "p620",
            Some("tsk_already_done"),
            "已有历史记忆条目",
        )
        .unwrap();

        let dry_opts = BackfillOptions {
            db_path: db_path.clone(),
            memory_root: mem_root.clone(),
            days: 14,
            limit: 40,
            project: None,
            host: "p620".to_owned(),
            dry_run: true,
            min_result_chars: MIN_BACKFILL_RESULT_CHARS,
        };
        let dry_report = backfill_from_engine_db_with_distiller(&dry_opts, |_| {
            unreachable!("dry_run must not distill")
        })
        .unwrap();
        assert_eq!(dry_report.scanned_tasks, 2);
        assert_eq!(dry_report.skipped_ephemeral, 1);
        assert_eq!(dry_report.skipped_existing, 1);
        assert_eq!(dry_report.eligible_tasks, 1);

        let live_opts = BackfillOptions {
            dry_run: false,
            ..dry_opts.clone()
        };
        let live_report = backfill_from_engine_db_with_distiller(&live_opts, |cand| {
            let entry = append_entry(
                &mem_root,
                cand.target_project.as_deref(),
                "research",
                &cand.host,
                Some(&cand.task_ref),
                "orion-hft OOS 回放验证通过：延迟 1.9ms 收益稳定",
            )?;
            Ok(vec![entry])
        })
        .unwrap();
        assert_eq!(live_report.distilled_tasks, 1);
        assert_eq!(live_report.entries_added_total, 1);
        assert_eq!(live_report.by_project["orion-hft"].research, 1);
        assert_eq!(live_report.by_project["orion-hft"].decisions, 0);

        // Second run must skip both tasks idempotently without invoking distiller.
        let rerun = backfill_from_engine_db_with_distiller(&live_opts, |_| {
            panic!("idempotent rerun must skip already-backfilled task_ref")
        })
        .unwrap();
        assert_eq!(rerun.scanned_tasks, 2);
        assert_eq!(rerun.skipped_existing, 2);
        assert_eq!(rerun.eligible_tasks, 0);
        assert_eq!(rerun.distilled_tasks, 0);
    }

    #[test]
    fn sanitize_generated_title_strips_noise_and_rejects_placeholders() {
        assert_eq!(
            sanitize_generated_title("  \"标题：Stage 4 零分配 Rust AVX2\" \n第二行忽略"),
            Some("Stage 4 零分配 Rust AVX2".to_owned())
        );
        assert_eq!(
            sanitize_generated_title_for_project(
                "orion-microfm「Stage 4 零分配 Rust AVX2」",
                Some("orion-microfm")
            ),
            Some("Stage 4 零分配 Rust AVX2".to_owned())
        );
        assert_eq!(
            sanitize_generated_title_for_project(
                "Orion-MicroFM: Stage 4 零分配 Rust AVX2",
                Some("orion-microfm")
            ),
            Some("Stage 4 零分配 Rust AVX2".to_owned())
        );
        assert_eq!(
            sanitize_generated_title("```\n# Task: Fix tmux session leak\n```"),
            Some("Fix tmux session leak".to_owned())
        );
        assert_eq!(sanitize_generated_title("Untitled task"), None);
        assert_eq!(sanitize_generated_title("任务"), None);
        assert_eq!(sanitize_generated_title("   "), None);
    }

    #[test]
    fn runtime_capabilities_includes_repo_steward_and_facts_contract() {
        assert!(RUNTIME_CAPABILITIES_BLOCK.contains("loop-job"));
        assert!(RUNTIME_CAPABILITIES_BLOCK.contains("[Live Repo Facts (FACTS.md)]"));
        assert!(RUNTIME_CAPABILITIES_BLOCK.contains("FACTS.md"));
        assert!(RUNTIME_CAPABILITIES_BLOCK.contains("AGENTS.md"));
        assert!(RUNTIME_CAPABILITIES_BLOCK.contains(".claude/worktrees/"));
        assert!(RUNTIME_CAPABILITIES_BLOCK.contains("/cold"));
        assert!(RUNTIME_CAPABILITIES_BLOCK.contains("Repo Steward"));
        assert!(RUNTIME_CAPABILITIES_BLOCK.contains("loop-auto/"));
    }

    #[test]
    fn inject_prompt_auto_loads_root_facts_md_before_capabilities_and_strips_cleanly() {
        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");
        let repo = dir.path().join("demo-repo");
        let nested = repo.join("crates/sub");
        fs::create_dir_all(repo.join(".git")).unwrap();
        fs::create_dir_all(&nested).unwrap();

        let mut facts = String::from(
            "# Demo Repo Facts\n\n## Core Modules & Entry Points\n- `crates/sub`: worker crate\n",
        );
        for i in 0..80 {
            facts.push_str(&format!("- detail line {i}\n"));
        }
        fs::write(repo.join("FACTS.md"), &facts).unwrap();

        // 1. Even with empty shared memory, FACTS.md is injected right before [Loop Runtime Capabilities].
        let injected_no_mem = inject_memory_into_prompt_with_workspace(
            &mem_root,
            Some("demo-repo"),
            Some(&nested),
            "修复 worker 边界条件",
            DEFAULT_PROMPT_MEMORY_CHARS,
        );
        let facts_pos = injected_no_mem
            .find(LIVE_REPO_FACTS_HEADER)
            .expect("FACTS header present");
        let cap_pos = injected_no_mem
            .find("[Loop Runtime Capabilities]")
            .expect("capabilities header present");
        let task_pos = injected_no_mem
            .find("[User Task]")
            .expect("user task header present");
        assert!(facts_pos < cap_pos && cap_pos < task_pos);
        assert!(injected_no_mem.contains("crates/sub"));
        // Verify 60-line cap took effect (line 75 must be truncated out).
        assert!(!injected_no_mem.contains("detail line 75"));
        assert_eq!(
            strip_injected_memory_prefix(&injected_no_mem),
            "修复 worker 边界条件"
        );

        // 2. With shared memory present, ordering is Shared Memory -> Live Repo Facts -> Capabilities -> User Task.
        append_entry(
            &mem_root,
            Some("demo-repo"),
            "decisions",
            "imac",
            Some("tsk_1"),
            "使用 crates/sub 作为主工作目录",
        )
        .unwrap();
        let injected_with_mem = inject_memory_into_prompt_with_workspace(
            &mem_root,
            Some("demo-repo"),
            Some(&nested),
            "修复 worker 边界条件",
            DEFAULT_PROMPT_MEMORY_CHARS,
        );
        let mem_pos = injected_with_mem
            .find("[Loop Shared Memory")
            .expect("memory header");
        let facts_pos2 = injected_with_mem
            .find(LIVE_REPO_FACTS_HEADER)
            .expect("facts header");
        let cap_pos2 = injected_with_mem
            .find("[Loop Runtime Capabilities]")
            .expect("cap header");
        let task_pos2 = injected_with_mem
            .find("[User Task]")
            .expect("user task header");
        assert!(mem_pos < facts_pos2 && facts_pos2 < cap_pos2 && cap_pos2 < task_pos2);
        assert_eq!(
            strip_injected_memory_prefix(&injected_with_mem),
            "修复 worker 边界条件"
        );

        // 3. with_runtime_capabilities_for_workspace also injects FACTS.md immediately before capabilities.
        let fallback_wire = with_runtime_capabilities_for_workspace("继续验证", Some(&nested));
        let f_pos = fallback_wire.find(LIVE_REPO_FACTS_HEADER).unwrap();
        let c_pos = fallback_wire.find("[Loop Runtime Capabilities]").unwrap();
        assert!(f_pos < c_pos);
        assert_eq!(strip_injected_memory_prefix(&fallback_wire), "继续验证");
    }

    #[test]
    fn capsule_whitelist_isolates_memory_and_strips_active_capsule_block() {
        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");
        let loop_ws = dir.path().join("loop");
        fs::create_dir_all(&loop_ws).unwrap();
        fs::write(loop_ws.join("FACTS.md"), "# LOOP Facts\n").unwrap();

        append_entry(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_loop"),
            "ADR-007 Rust is sole backend runtime",
        )
        .unwrap();
        append_entry(
            &mem_root,
            Some("orion-hft"),
            "research",
            "p620",
            Some("tsk_orion"),
            "leadmm slippage alpha only for ORION",
        )
        .unwrap();
        append_entry(
            &mem_root,
            None,
            "decisions",
            "p620",
            Some("tsk_global"),
            "global memory excluded unless whitelisted",
        )
        .unwrap();

        let loop_cap = crate::engine::capsules::builtin_capsules()
            .into_iter()
            .find(|c| c.id == "loop-dev")
            .unwrap();

        let user_task_prompt =
            "给 MonitorApp 加一个胶囊按钮（遵循 ADR-007 Rust 约束，隔离 leadmm 与 global）";
        let injected = inject_memory_into_prompt_with_capsule(
            &mem_root,
            Some("loop"),
            Some(&loop_ws),
            Some(&loop_cap),
            false,
            &[],
            user_task_prompt,
            DEFAULT_PROMPT_MEMORY_CHARS,
        );

        // Control-plane Global Iron Rules live in routing-policy.json, never polluting worker prompts.
        assert!(!injected.contains(GLOBAL_IRON_RULES_HEADER));
        assert!(!injected.contains("global memory excluded unless whitelisted"));
        assert!(injected.contains("ADR-007 Rust is sole backend runtime"));
        assert!(!injected.contains("leadmm slippage alpha only for ORION"));
        assert!(injected.contains("[Active Memory Capsule: Loop 开发]"));
        assert!(injected.contains("MCP Whitelist: github, imac-loop, loop"));
        assert!(injected.contains(LIVE_REPO_FACTS_HEADER));
        assert!(injected.contains("[Loop Runtime Capabilities]"));
        assert_eq!(strip_injected_memory_prefix(&injected), user_task_prompt);

        // Bare mode skips shared memory and capsule block completely.
        let bare = inject_memory_into_prompt_with_capsule(
            &mem_root,
            Some("loop"),
            Some(&loop_ws),
            None,
            true,
            &[],
            "纯裸奔测试",
            DEFAULT_PROMPT_MEMORY_CHARS,
        );
        assert_eq!(bare, "纯裸奔测试");
    }

    #[test]
    fn merge_markdown_stdin_json_syncs_capsules_when_requested_and_stays_backwards_compatible() {
        let dir = tempfile::tempdir().unwrap();
        let hub_mem = dir.path().join("hub/memory");
        let hub_caps = crate::engine::capsules::capsules_root_for_memory_root(&hub_mem);
        let peer_mem = dir.path().join("peer/memory");
        let peer_caps = crate::engine::capsules::capsules_root_for_memory_root(&peer_mem);

        append_entry(
            &hub_mem,
            Some("loop"),
            "decisions",
            "p620",
            None,
            "Hub decision",
        )
        .unwrap();
        crate::engine::capsules::upsert_capsule(
            &hub_caps,
            crate::engine::capsules::MemoryCapsule {
                id: "hub-custom".to_owned(),
                name: "Hub Custom".to_owned(),
                icon: "sparkles".to_owned(),
                origin: crate::engine::capsules::CapsuleOrigin::Custom,
                description: "Created on hub".to_owned(),
                repos: vec!["loop".to_owned()],
                memory_projects: vec!["loop".to_owned()],
                mcps: Vec::new(),
                skills_and_runbooks: Vec::new(),
                routing_hint: String::new(),
                keywords: Vec::new(),
                use_count: 3,
                updated_at: String::new(),
                preference_signals: Default::default(),
                external_sources: Vec::new(),
                learned_skills: Vec::new(),
            },
        )
        .unwrap();

        // 1. Legacy caller sends only `.md` keys -> response contains NO `__capsules__/` keys.
        let legacy_payload = serde_json::to_string(&collect_local_markdown(&peer_mem)).unwrap();
        let legacy_resp: BTreeMap<String, String> =
            serde_json::from_str(&merge_markdown_stdin_json(&hub_mem, &legacy_payload).unwrap())
                .unwrap();
        assert!(
            legacy_resp
                .keys()
                .all(|k| !k.starts_with(CAPSULE_SYNC_PREFIX))
        );
        assert!(legacy_resp.contains_key("projects/loop/decisions.md"));

        // 2. Capsule-aware caller includes `__capsules__/` -> bidirectional capsule merge occurs.
        crate::engine::capsules::upsert_capsule(
            &peer_caps,
            crate::engine::capsules::MemoryCapsule {
                id: "peer-custom".to_owned(),
                name: "Peer Custom".to_owned(),
                icon: "cpu".to_owned(),
                origin: crate::engine::capsules::CapsuleOrigin::Custom,
                description: "Created on peer".to_owned(),
                repos: Vec::new(),
                memory_projects: vec!["peer".to_owned()],
                mcps: Vec::new(),
                skills_and_runbooks: Vec::new(),
                routing_hint: String::new(),
                keywords: Vec::new(),
                use_count: 2,
                updated_at: String::new(),
                preference_signals: Default::default(),
                external_sources: Vec::new(),
                learned_skills: Vec::new(),
            },
        )
        .unwrap();

        let mut wire = collect_local_markdown(&peer_mem);
        wire.insert(CAPSULE_SYNC_MANIFEST_KEY.to_owned(), "{}".to_owned());
        for (name, content) in crate::engine::capsules::collect_local_capsules(&peer_caps) {
            wire.insert(format!("{CAPSULE_SYNC_PREFIX}{name}"), content);
        }
        let resp: BTreeMap<String, String> = serde_json::from_str(
            &merge_markdown_stdin_json(&hub_mem, &serde_json::to_string(&wire).unwrap()).unwrap(),
        )
        .unwrap();
        assert!(resp.contains_key("__capsules__/hub-custom.json"));
        assert!(resp.contains_key("__capsules__/peer-custom.json"));
        assert!(hub_caps.join("peer-custom.json").is_file());
    }

    #[test]
    fn consolidate_memory_demotes_leaked_global_entries_and_merges_with_tombstones() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();

        let iron = append_entry(
            root,
            None,
            "decisions",
            "p620",
            None,
            "Loop 4-tier routing: System 2 DeepSeek Flash for triage & distill",
        )
        .unwrap();
        let leaked = append_entry(
            root,
            None,
            "decisions",
            "p620",
            Some("tsk_leak"),
            "cruise.rs caps proposals at 10 per run",
        )
        .unwrap();
        let dup1 = append_entry(
            root,
            None,
            "decisions",
            "imac",
            None,
            "p620 unified loop-job spine for >30s jobs",
        )
        .unwrap();
        let dup2 = append_entry(
            root,
            None,
            "decisions",
            "p620",
            None,
            "p620 loop-exp records all job metrics",
        )
        .unwrap();

        let opts = ConsolidateOptions {
            memory_root: root.to_path_buf(),
            project: None,
            host: "imac".to_owned(),
            dry_run: false,
        };
        let report = consolidate_memory_with_planner(&opts, |scope, _known, _entries| {
            assert_eq!(scope, "global");
            Ok(ConsolidationPlan {
                demote: vec![ConsolidationDemote {
                    id: leaked.id.clone(),
                    target_project: "loop".to_owned(),
                    bucket: Some("decisions".to_owned()),
                }],
                merge: vec![ConsolidationMerge {
                    bucket: "decisions".to_owned(),
                    text: "p620 unified loop-job & loop-exp spine for all >30s jobs".to_owned(),
                    replaces_ids: vec![dup1.id.clone(), dup2.id.clone()],
                }],
                archive_ids: Vec::new(),
                promote_to_global: Vec::new(),
                summary: "下沉 1 条并合并 2 条全局铁律".to_owned(),
            })
        })
        .unwrap();

        assert_eq!(report.scanned_entries, 4);
        assert_eq!(report.demoted_to_project, 1);
        assert_eq!(report.merged_count, 1);
        assert_eq!(report.remaining_entries, 2);

        // Verify global active entries contain only the 2 crisp iron rules
        let global_active = read_whitelist_entries(root, &["global".to_owned()], None, None, 20);
        assert_eq!(global_active.len(), 2);
        assert!(global_active.iter().any(|e| e.id == iron.id));
        assert!(
            global_active
                .iter()
                .any(|e| e.text.contains("loop-job & loop-exp"))
        );
        assert!(!global_active.iter().any(|e| e.text.contains("cruise.rs")));

        // Verify leaked entry moved to `loop` project
        let loop_active = read_whitelist_entries(root, &["loop".to_owned()], None, None, 20);
        assert_eq!(loop_active.len(), 1);
        assert!(loop_active[0].text.contains("cruise.rs"));

        // Verify CRDT tombstones exist in global so peer sync never resurrects demoted/merged items
        let global_all = read_entries_with_options(root, None, None, None, 20, true);
        assert!(global_all.iter().any(|e| e.id == leaked.id && e.deleted));
        assert!(global_all.iter().any(|e| e.id == dup1.id && e.deleted));
        assert!(global_all.iter().any(|e| e.id == dup2.id && e.deleted));
    }

    #[test]
    fn strip_html_and_learn_skill_merge_in_place_preserving_hits() {
        let html = "<html><head><style>body{color:red}</style><script>alert(1)</script></head><body><h1>Rust Tips</h1><p>Use <code>cargo clippy</code> &amp; tests.</p></body></html>";
        let text = strip_html_to_text(html);
        assert!(text.contains("Rust Tips"));
        assert!(text.contains("cargo clippy & tests."));
        assert!(!text.contains("alert(1)"));
        assert!(!text.contains("color:red"));

        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");
        let cap_root = dir.path().join("capsules");
        let doc_file = dir.path().join("guide.md");
        fs::write(
            &doc_file,
            "# SQLite WAL 指南\n每次打开连接设置 busy_timeout=5000ms",
        )
        .unwrap();

        crate::engine::capsules::ensure_builtin_capsules(&cap_root).unwrap();
        crate::engine::capsules::replace_capsule_skills(
            &cap_root,
            "loop-dev",
            vec![crate::engine::capsules::CapsuleSkill {
                id: "sqlite-wal".to_owned(),
                title: "SQLite 并发".to_owned(),
                body: "开启 WAL 模式".to_owned(),
                hits: 7,
                created_at: "2026-12-01T00:00:00Z".to_owned(),
                last_used_at: "2026-12-02T00:00:00Z".to_owned(),
                source_hint: Some("old".to_owned()),
                ..Default::default()
            }],
        )
        .unwrap();

        let opts = LearnSkillOptions {
            memory_root: mem_root,
            capsules_root: cap_root.clone(),
            capsule_id: Some("loop-dev".to_owned()),
            workspace: None,
            text: None,
            url: None,
            file_path: Some(doc_file),
        };
        let report = learn_skill_with_planner(
            &opts,
            false,
            |cap, existing, source_kind, source_hint, material| {
                assert_eq!(cap.id, "loop-dev");
                assert_eq!(existing.len(), 1);
                assert_eq!(source_kind, "file");
                assert_eq!(source_hint, "guide.md");
                assert!(material.contains("busy_timeout=5000ms"));
                Ok(SkillRewritePlan {
                    skills: vec![SkillDraftItem {
                        id: "sqlite-wal".to_owned(),
                        title: "SQLite 并发".to_owned(),
                        body: "开启 WAL 并设置 busy_timeout=5000ms".to_owned(),
                    }],
                    summary: "已合并 SQLite WAL 规范".to_owned(),
                })
            },
        )
        .unwrap();

        assert_eq!(report.before_count, 1);
        assert_eq!(report.after_count, 1);
        assert_eq!(report.skills[0].id, "sqlite-wal");
        assert_eq!(report.skills[0].hits, 7);
        assert_eq!(report.skills[0].created_at, "2026-12-01T00:00:00Z");
        assert_eq!(report.skills[0].source_hint.as_deref(), Some("guide.md"));
        assert!(report.skills[0].body.contains("busy_timeout=5000ms"));
    }

    #[test]
    fn distill_task_completion_prompt_excludes_transient_drift_and_fault_snapshots() {
        let prompt = DISTILL_TASK_COMPLETION_SYSTEM_PROMPT;
        // Must explicitly keep durable cross-session architectural constraints, decisions & reusable laws.
        assert!(prompt.contains("architectural constraints"));
        assert!(prompt.contains("verified engineering decisions"));
        assert!(prompt.contains("reusable contracts/laws"));
        // Must explicitly skip one-off version/binary drift, temporary state drift, pending checks & transient race/error snapshots.
        assert!(prompt.contains("one-off version lag or stale binary/build drift"));
        assert!(prompt.contains("temporary workspace/runtime state drift"));
        assert!(prompt.contains("待核对现状"));
        assert!(prompt.contains("single-incident transient race/error/log snapshots"));
        assert!(prompt.contains("Return []"));
    }

    #[test]
    fn collect_project_reality_context_reads_facts_and_git_log_and_degrades_for_non_git() {
        let dir = tempfile::tempdir().unwrap();
        let git_repo = dir.path().join("reality-demo-repo");
        fs::create_dir_all(&git_repo).unwrap();

        let run_git = |args: &[&str]| {
            let out = Command::new("git")
                .env_remove("GIT_DIR")
                .env_remove("GIT_WORK_TREE")
                .env_remove("GIT_INDEX_FILE")
                .arg("-C")
                .arg(&git_repo)
                .args(args)
                .output()
                .expect("git invocation");
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
        };

        run_git(&["init", "-q"]);
        run_git(&["config", "user.name", "Loop Test"]);
        run_git(&["config", "user.email", "loop-test@example.com"]);

        // Write a FACTS.md exceeding MAX_CONSOLIDATE_REALITY_FACTS_CHARS (3600) within <= 60 lines.
        let mut long_facts = String::from("# Reality Demo Facts\n- core_marker: engine-v2\n");
        for i in 0..56 {
            long_facts.push_str(&format!(
                "- detail_{i:02}: deterministic-check-payload-0123456789abcdef0123456789\n"
            ));
        }
        assert!(long_facts.chars().count() > MAX_CONSOLIDATE_REALITY_FACTS_CHARS);
        fs::write(git_repo.join("FACTS.md"), &long_facts).unwrap();

        // Create 22 commits to verify `git log -n 20 --oneline` caps output at 20 commits.
        let log_file = git_repo.join("history.txt");
        for i in 1..=22 {
            fs::write(&log_file, format!("step {i}\n")).unwrap();
            run_git(&["add", "history.txt"]);
            run_git(&["commit", "-q", "-m", &format!("chore: commit #{i:02}")]);
        }

        // 1. Direct repo collection returns FACTS.md (<= 3600 chars) + latest 20 commits.
        let ctx = collect_project_reality_context_from_repo(&git_repo)
            .expect("git repo should produce reality context");
        assert!(ctx.contains("[FACTS.md]"));
        assert!(ctx.contains("core_marker: engine-v2"));
        assert!(ctx.contains("[Recent Git Log (-n 20)]"));
        assert!(ctx.contains("chore: commit #22"));
        assert!(ctx.contains("chore: commit #03"));
        assert!(!ctx.contains("chore: commit #02"));
        assert!(!ctx.contains("chore: commit #01"));

        let facts_start = ctx.find("[FACTS.md]\n").unwrap() + "[FACTS.md]\n".len();
        let facts_end = ctx.find("\n[Recent Git Log").unwrap();
        let facts_slice = &ctx[facts_start..facts_end];
        assert!(
            facts_slice.chars().count() <= MAX_CONSOLIDATE_REALITY_FACTS_CHARS,
            "FACTS slice len {} exceeded {}",
            facts_slice.chars().count(),
            MAX_CONSOLIDATE_REALITY_FACTS_CHARS
        );

        let commit_lines: Vec<&str> = ctx[facts_end..]
            .lines()
            .filter(|l| l.starts_with("- "))
            .collect();
        assert_eq!(commit_lines.len(), MAX_CONSOLIDATE_REALITY_GIT_COMMITS);

        // 2. Colocated engine.sqlite3 `workspace_memory` resolves project scope cleanly.
        let data_root = dir.path().join("loop-data");
        let mem_root = data_root.join("memory");
        fs::create_dir_all(&mem_root).unwrap();
        let store = crate::engine::Store::open(&data_root.join("engine.sqlite3")).unwrap();
        store
            .upsert_workspace_memory(
                &git_repo.to_string_lossy(),
                "reality-demo-repo",
                None,
                Some("demo"),
            )
            .unwrap();
        let via_db = collect_project_reality_context(&mem_root, "reality-demo-repo")
            .expect("workspace_memory lookup should resolve git repo");
        assert!(via_db.contains("chore: commit #22"));
        assert!(collect_project_reality_context(&mem_root, "global").is_none());

        // 3. Non-git directory silently degrades to None even if FACTS.md is present.
        let non_git_dir = dir.path().join("non-git-research-dir");
        fs::create_dir_all(&non_git_dir).unwrap();
        fs::write(non_git_dir.join("FACTS.md"), "# Non-Git Facts\n- orphan\n").unwrap();
        assert!(collect_project_reality_context_from_repo(&non_git_dir).is_none());
        store
            .upsert_workspace_memory(
                &non_git_dir.to_string_lossy(),
                "non-git-research-dir",
                None,
                None,
            )
            .unwrap();
        assert!(collect_project_reality_context(&mem_root, "non-git-research-dir").is_none());
        assert!(
            resolve_project_git_root("non-git-research-dir", &[], &[dir.path().to_path_buf()])
                .is_none()
        );

        // 4. Chunk user prompt injects `[Project Reality Anchor]` before `[Active Entries]`.
        let now = DateTime::parse_from_rfc3339("2026-12-20T12:00:00Z")
            .unwrap()
            .with_timezone(&Utc);
        let sample_entry = MemoryEntry {
            id: "e1".to_owned(),
            timestamp: "2026-12-19T00:00:00Z".to_owned(),
            updated_at: "2026-12-19T00:00:00Z".to_owned(),
            host: "p620".to_owned(),
            project: "reality-demo-repo".to_owned(),
            bucket: "decisions".to_owned(),
            task_ref: None,
            text: "legacy decision".to_owned(),
            deleted: false,
            ..Default::default()
        };
        let prompt = format_consolidation_chunk_user_prompt(
            "reality-demo-repo",
            &["reality-demo-repo".to_owned()],
            Some(&ctx),
            &[sample_entry],
            now,
        );
        let anchor_pos = prompt.find("[Project Reality Anchor]").unwrap();
        let entries_pos = prompt.find("[Active Entries]").unwrap();
        assert!(anchor_pos < entries_pos);
        assert!(prompt.contains("chore: commit #22"));
    }

    #[test]
    fn format_consolidation_entry_line_marks_only_stale_non_falsified_research() {
        assert_eq!(STALE_RESEARCH_DAYS, 14);
        let now = DateTime::parse_from_rfc3339("2026-12-20T12:00:00Z")
            .unwrap()
            .with_timezone(&Utc);

        let make_entry =
            |id: &str, bucket: &str, ts: &str, updated_at: &str, text: &str| MemoryEntry {
                id: id.to_owned(),
                timestamp: ts.to_owned(),
                updated_at: updated_at.to_owned(),
                host: "p620".to_owned(),
                project: "loop".to_owned(),
                bucket: bucket.to_owned(),
                task_ref: None,
                text: text.to_owned(),
                deleted: false,
                ..Default::default()
            };

        // >14d research (14d + 1s ago) -> marked stale_research=true (>14d).
        let stale_research = make_entry(
            "r_stale",
            "research",
            "2026-12-01T00:00:00Z",
            "2026-12-06T11:59:59Z",
            "exploratory latency hypothesis",
        );
        let stale_line = format_consolidation_entry_line(&stale_research, now);
        assert!(stale_line.contains("stale_research=true (>14d)"));

        // >14d research with empty updated_at falls back to timestamp -> marked stale.
        let stale_fallback = make_entry(
            "r_fallback",
            "research",
            "2026-12-01T00:00:00Z",
            "",
            "old unedited research note",
        );
        assert!(
            format_consolidation_entry_line(&stale_fallback, now)
                .contains("stale_research=true (>14d)")
        );

        // Exactly 14d research (<= 14d) -> NOT marked stale.
        let boundary_research = make_entry(
            "r_boundary",
            "research",
            "2026-12-01T00:00:00Z",
            "2026-12-06T12:00:00Z",
            "boundary 14d research note",
        );
        assert!(
            !format_consolidation_entry_line(&boundary_research, now)
                .contains("stale_research=true")
        );

        // Old timestamp but recently edited updated_at (<= 14d) -> NOT marked stale.
        let refreshed_research = make_entry(
            "r_fresh",
            "research",
            "2026-11-01T00:00:00Z",
            "2026-12-18T12:00:00Z",
            "recently refreshed research note",
        );
        assert!(
            !format_consolidation_entry_line(&refreshed_research, now)
                .contains("stale_research=true")
        );

        // >14d decisions entry -> NOT marked stale.
        let old_decision = make_entry(
            "d_old",
            "decisions",
            "2026-11-01T00:00:00Z",
            "2026-11-01T00:00:00Z",
            "durable architecture decision",
        );
        assert!(
            !format_consolidation_entry_line(&old_decision, now).contains("stale_research=true")
        );

        // >14d [FALSIFIED] research entry -> NOT marked stale (case-insensitive).
        let falsified_upper = make_entry(
            "r_falsified_u",
            "research",
            "2026-11-01T00:00:00Z",
            "2026-11-01T00:00:00Z",
            "[FALSIFIED] dead-end feature hypothesis",
        );
        let falsified_lower = make_entry(
            "r_falsified_l",
            "research",
            "2026-11-01T00:00:00Z",
            "2026-11-01T00:00:00Z",
            "[falsified] lowercase dead-end marker",
        );
        assert!(
            !format_consolidation_entry_line(&falsified_upper, now).contains("stale_research=true")
        );
        assert!(
            !format_consolidation_entry_line(&falsified_lower, now).contains("stale_research=true")
        );
    }

    #[test]
    fn consolidate_project_system_prompt_enforces_reality_alignment_and_stale_decay() {
        let prompt = CONSOLIDATE_PROJECT_SYSTEM_PROMPT;
        // Reality alignment rules against FACTS.md and recent git commits.
        assert!(prompt.contains("[Project Reality Anchor]"));
        assert!(prompt.contains("FACTS.md"));
        assert!(prompt.contains("git log -n 20 --oneline"));
        assert!(prompt.contains("fixed/resolved by recent commits"));
        assert!(prompt.contains("transient fault"));
        assert!(prompt.contains("version drift"));
        assert!(prompt.contains("archive_ids"));
        assert!(prompt.contains("tombstone"));
        // Stale research 14-day soft-decay rule with promotion exception and [FALSIFIED] preservation.
        assert!(prompt.contains("stale_research=true"));
        assert!(prompt.contains("14 days"));
        assert!(prompt.contains("decisions"));
        assert!(prompt.contains("[FALSIFIED]"));
    }

    #[test]
    fn learn_skill_with_planner_avoids_note_shell_and_leaves_zero_disk_residue_on_failure() {
        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");
        let cap_root = dir.path().join("capsules");
        crate::engine::capsules::ensure_builtin_capsules(&cap_root).unwrap();
        let builtin_files: BTreeSet<String> =
            crate::engine::capsules::collect_local_capsules(&cap_root)
                .into_keys()
                .collect();

        let opts = LearnSkillOptions {
            memory_root: mem_root.clone(),
            capsules_root: cap_root.clone(),
            capsule_id: None,
            workspace: None,
            text: Some("咖啡烘焙曲线控制：一爆后降低火力保持发展率百分之十八".to_owned()),
            url: None,
            file_path: None,
        };

        // 1. Planner error -> candidate is never `note`/`[Note]`, and no new `.json` persists on disk.
        let err =
            learn_skill_with_planner(&opts, false, |cap, _existing, _kind, _hint, material| {
                assert_ne!(cap.id, "note");
                assert_ne!(cap.name, "[Note]");
                assert!(material.starts_with("[Note]\n"));
                Err("PLANNER_BOOM".into())
            })
            .unwrap_err();
        assert_eq!(err, "PLANNER_BOOM");
        let after_err_files: BTreeSet<String> =
            crate::engine::capsules::collect_local_capsules(&cap_root)
                .into_keys()
                .collect();
        assert_eq!(after_err_files, builtin_files);

        // 2. Empty planned skills -> `LEARN_SKILL_EMPTY_RESULT` and still zero new `.json` on disk.
        let empty_err = learn_skill_with_planner(&opts, false, |_cap, _existing, _k, _h, _m| {
            Ok(SkillRewritePlan {
                skills: Vec::new(),
                summary: String::new(),
            })
        })
        .unwrap_err();
        assert_eq!(empty_err, "LEARN_SKILL_EMPTY_RESULT");
        let after_empty_files: BTreeSet<String> =
            crate::engine::capsules::collect_local_capsules(&cap_root)
                .into_keys()
                .collect();
        assert_eq!(after_empty_files, builtin_files);

        // 3. Explicit existing capsule failure must NOT bump its `use_count`.
        let before_loop_uses = crate::engine::capsules::load_capsule(&cap_root, "loop-dev")
            .unwrap()
            .unwrap()
            .use_count;
        let explicit_opts = LearnSkillOptions {
            capsule_id: Some("loop-dev".to_owned()),
            ..opts.clone()
        };
        let _ = learn_skill_with_planner(&explicit_opts, false, |_cap, _e, _k, _h, _m| {
            Err("TRANSIENT_ERR".into())
        })
        .unwrap_err();
        let after_loop_uses = crate::engine::capsules::load_capsule(&cap_root, "loop-dev")
            .unwrap()
            .unwrap()
            .use_count;
        assert_eq!(after_loop_uses, before_loop_uses);

        // 4. Successful planning atomically persists the new domain capsule with learned skills.
        let report = learn_skill_with_planner(&opts, false, |cap, _e, _k, _h, _m| {
            assert_ne!(cap.id, "note");
            assert_ne!(cap.name, "[Note]");
            Ok(SkillRewritePlan {
                skills: vec![SkillDraftItem {
                    id: "roast-development".to_owned(),
                    title: "一爆后控火发展率".to_owned(),
                    body: "一爆开始后下调火力，控制发展率在 18%-22% 区间".to_owned(),
                }],
                summary: "已学习咖啡烘焙控制技巧".to_owned(),
            })
        })
        .unwrap();
        assert_ne!(report.capsule_id, "note");
        assert_ne!(report.capsule_name, "[Note]");
        assert_eq!(report.after_count, 1);
        let persisted = crate::engine::capsules::load_capsule(&cap_root, &report.capsule_id)
            .unwrap()
            .expect("new auto capsule should exist after successful learning");
        assert_eq!(persisted.learned_skills.len(), 1);
        assert_eq!(persisted.learned_skills[0].id, "roast-development");
    }

    #[test]
    fn merge_markdown_stdin_json_propagates_capsule_tombstones_and_keeps_legacy_manifest_compat() {
        let dir = tempfile::tempdir().unwrap();
        let hub_mem = dir.path().join("hub/memory");
        let hub_caps = crate::engine::capsules::capsules_root_for_memory_root(&hub_mem);
        let peer_mem = dir.path().join("peer/memory");
        let peer_caps = crate::engine::capsules::capsules_root_for_memory_root(&peer_mem);

        let shared_cap = crate::engine::capsules::MemoryCapsule {
            id: "stale-note".to_owned(),
            name: "Stale Note".to_owned(),
            icon: "sparkles".to_owned(),
            origin: crate::engine::capsules::CapsuleOrigin::Auto,
            description: "To be deleted".to_owned(),
            repos: Vec::new(),
            memory_projects: vec!["stale-note".to_owned()],
            mcps: Vec::new(),
            skills_and_runbooks: Vec::new(),
            routing_hint: String::new(),
            keywords: Vec::new(),
            use_count: 1,
            updated_at: "2026-12-10T00:00:00Z".to_owned(),
            preference_signals: Default::default(),
            external_sources: Vec::new(),
            learned_skills: Vec::new(),
        };
        crate::engine::capsules::save_capsule(&hub_caps, &shared_cap).unwrap();
        crate::engine::capsules::save_capsule(&peer_caps, &shared_cap).unwrap();

        // Peer deletes the capsule, generating a tombstone in `.tombstones.json`.
        crate::engine::capsules::delete_capsule(&peer_caps, "stale-note").unwrap();
        assert!(!peer_caps.join("stale-note.json").is_file());
        let peer_tombstones = crate::engine::capsules::load_capsule_tombstones(&peer_caps);
        assert!(peer_tombstones.contains_key("stale-note"));

        // Peer syncs to Hub carrying tombstones in `__capsules__/.manifest`.
        let mut wire = collect_local_markdown(&peer_mem);
        wire.insert(
            CAPSULE_SYNC_MANIFEST_KEY.to_owned(),
            encode_capsule_sync_manifest(&peer_tombstones),
        );
        for (name, content) in crate::engine::capsules::collect_local_capsules(&peer_caps) {
            wire.insert(format!("{CAPSULE_SYNC_PREFIX}{name}"), content);
        }
        let resp: BTreeMap<String, String> = serde_json::from_str(
            &merge_markdown_stdin_json(&hub_mem, &serde_json::to_string(&wire).unwrap()).unwrap(),
        )
        .unwrap();

        // Hub must suppress and physically delete its older `stale-note.json`, and echo tombstone.
        assert!(!resp.contains_key("__capsules__/stale-note.json"));
        assert!(!hub_caps.join("stale-note.json").is_file());
        let resp_tombstones = decode_capsule_sync_manifest(
            resp.get(CAPSULE_SYNC_MANIFEST_KEY)
                .map(String::as_str)
                .unwrap_or("{}"),
        );
        assert!(resp_tombstones.contains_key("stale-note"));

        // Legacy peer sending `{}` manifest with an older copy of `stale-note.json` is still
        // cleanly handled and suppressed by Hub's tombstone without breaking backwards compatibility.
        let mut legacy_wire = BTreeMap::new();
        legacy_wire.insert(CAPSULE_SYNC_MANIFEST_KEY.to_owned(), "{}".to_owned());
        legacy_wire.insert(
            "__capsules__/stale-note.json".to_owned(),
            serde_json::to_string(&shared_cap).unwrap(),
        );
        let legacy_resp: BTreeMap<String, String> = serde_json::from_str(
            &merge_markdown_stdin_json(&hub_mem, &serde_json::to_string(&legacy_wire).unwrap())
                .unwrap(),
        )
        .unwrap();
        assert!(!legacy_resp.contains_key("__capsules__/stale-note.json"));
        assert!(!hub_caps.join("stale-note.json").is_file());
    }

    #[test]
    fn provider_capabilities_and_ephemeral_distill_guards_match_cli_surface() {
        let pi_prompt = with_runtime_capabilities_for_provider("分析分片", None, Some("pi"));
        assert!(pi_prompt.contains("inspect_artifact"));
        assert!(pi_prompt.contains("codemode"));

        let agy_prompt = with_runtime_capabilities_for_provider("修复状态机", None, Some("agy"));
        assert!(!agy_prompt.contains("loop-pi-kit"));
        assert!(!agy_prompt.contains("codemode"));
        assert!(agy_prompt.contains("loop_inspect_artifact"));
        assert!(agy_prompt.contains("loop-job inspect"));
        assert!(agy_prompt.contains(".venv/bin/python"));
        assert!(agy_prompt.contains("cargo test --lib"));

        assert!(should_skip_workspace_distill(
            "/tmp/loop-ab-20261215/t1-neon",
            "t1-neon"
        ));
        assert!(should_skip_workspace_distill("/private/tmp", "tmp"));
        assert!(should_skip_workspace_distill("/home/pvxlabs", "pvxlabs"));
        assert!(!should_skip_workspace_distill(
            "/Users/tinzleung/github/loop",
            "loop"
        ));
    }

    #[test]
    fn v2_index_progressive_disclosure_bitemporal_invalidation_and_utility_feedback() {
        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");
        let cap_root = crate::engine::capsules::capsules_root_for_memory_root(&mem_root);
        let loop_ws = dir.path().join("loop");
        fs::create_dir_all(&loop_ws).unwrap();
        fs::write(
            loop_ws.join("FACTS.md"),
            "# LOOP Facts\n- `kernel/src/engine/store.rs`: SQLite WAL authority\n",
        )
        .unwrap();

        // 1. Seed a long entry, a falsified entry, and an old entry that will be superseded.
        let old_entry = append_entry(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_old"),
            "旧路由方案：L1 默认使用 Hydrogen 模型处理日常任务",
        )
        .unwrap();
        let long_body = format!(
            "SQLite WAL 写锁规范：Store::submit_with_isolation 必须在 IMMEDIATE 事务内原子写入 tasks 与 task.queued 事件，严禁跨进程裸写 {}",
            "补充背景细节".repeat(18)
        );
        let long_entry = append_entry_with_meta(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_wal"),
            &long_body,
            Some("SQLite WAL IMMEDIATE 事务锁规范"),
            vec!["kernel/src/engine/store.rs".to_owned()],
        )
        .unwrap();
        let falsified = append_entry(
            &mem_root,
            Some("loop"),
            "research",
            "p620",
            Some("tsk_falsified"),
            "[FALSIFIED] 在 store.rs 中关闭 busy_timeout 会导致并发 MCP 提交立即报 SQLITE_BUSY",
        )
        .unwrap();

        // 2. Bi-temporal invalidation via distilled item with `supersedes_ids`
        let new_entries = apply_distilled_items_for_test(
            &mem_root,
            Some("loop"),
            "imac",
            "tsk_new_route",
            vec![DistilledItem {
                bucket: "decisions".to_owned(),
                scope: "project".to_owned(),
                tier: None,
                text: "新路由方案：Hydrogen 已下线并统一替换为 Helium 走 agy CLI".to_owned(),
                summary: Some("Hydrogen 下线替换为 Helium 走 agy".to_owned()),
                paths: vec!["kernel/src/engine/supervisor/router.rs".to_owned()],
                supersedes_ids: vec![old_entry.id.clone()],
            }],
        );
        assert_eq!(new_entries.len(), 1);

        // Superseded entry is hidden from active reads & L1 index, but preserved in audit history!
        let active_only = read_entries(&mem_root, Some("loop"), None, None, 20);
        assert!(active_only.iter().all(|e| e.id != old_entry.id));
        let with_invalidated =
            read_entries_with_full_options(&mem_root, Some("loop"), None, None, 20, false, true);
        let old_reloaded = with_invalidated
            .iter()
            .find(|e| e.id == old_entry.id)
            .expect("superseded entry preserved on disk");
        assert_eq!(
            old_reloaded.superseded_by.as_deref(),
            Some(new_entries[0].id.as_str())
        );
        assert!(old_reloaded.invalidated_at.is_some());

        // 3. Compose V2 prompt: long entry appears ONLY as 1-line summary in L1 Index,
        //    matching [FALSIFIED] auto-inlines, superseded entry is absent, total overhead < 2,300 chars!
        crate::engine::capsules::ensure_builtin_capsules(&cap_root).unwrap();
        let loop_cap = crate::engine::capsules::load_capsule(&cap_root, "loop-dev")
            .unwrap()
            .unwrap();
        let user_prompt = "检查 kernel/src/engine/store.rs 的 busy_timeout 与 WAL 事务锁";
        let composed = compose_capsule_prompt_v2(
            &mem_root,
            Some("loop"),
            Some(&loop_ws),
            Some(&loop_cap),
            false,
            &[],
            user_prompt,
            DEFAULT_MEMORY_INDEX_CHARS,
            Some("agy"),
            false,
        );
        assert!(
            composed
                .effective_prompt
                .contains(MEMORY_INDEX_HEADER_PREFIX)
        );
        assert!(
            composed
                .effective_prompt
                .contains("SQLite WAL IMMEDIATE 事务锁规范")
        );
        assert!(
            !composed
                .effective_prompt
                .contains(&"补充背景细节".repeat(10))
        );
        assert!(composed.effective_prompt.contains("[FALSIFIED"));
        assert!(!composed.effective_prompt.contains("旧路由方案"));
        // Provider=agy omits pi-only `inspect_artifact` / (`loop-pi-kit`) / codemode while advertising loop_inspect_artifact!
        assert!(!composed.effective_prompt.contains("`inspect_artifact`"));
        assert!(!composed.effective_prompt.contains("(`loop-pi-kit`)"));
        assert!(!composed.effective_prompt.contains("（loop-pi-kit）"));
        assert!(!composed.effective_prompt.contains("codemode"));
        assert!(composed.effective_prompt.contains("loop_inspect_artifact"));
        let injected_overhead = composed
            .effective_prompt
            .chars()
            .count()
            .saturating_sub(user_prompt.chars().count());
        assert!(
            injected_overhead < 2300,
            "expected V2 overhead < 2300 chars, got {injected_overhead}"
        );
        assert_eq!(
            strip_injected_memory_prefix(&composed.effective_prompt),
            user_prompt
        );

        // 4. On-demand expansion fetches full body & increments expansion count
        let expanded = expand_memory_and_skills(
            &mem_root,
            &cap_root,
            &[
                format!("m:{}", long_entry.id),
                format!("m:{}", old_entry.id),
            ],
            Some("loop-dev"),
        )
        .unwrap();
        let items = expanded["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        assert!(items[0]["text"].as_str().unwrap().contains("补充背景细节"));

        // 5. Outcome-weighted settlement boosts expanded PASS entry & increments unexpanded exposures
        settle_task_memory_feedback(
            &mem_root,
            &cap_root,
            Some("loop-dev"),
            &[long_entry.id.clone(), falsified.id.clone()],
            &[long_entry.id.clone()],
            &[],
            OutcomePolarity::Positive(2),
        )
        .unwrap();
        let after_feedback = read_entries(&mem_root, Some("loop"), None, None, 20);
        let updated_long = after_feedback
            .iter()
            .find(|e| e.id == long_entry.id)
            .unwrap();
        let updated_falsified = after_feedback
            .iter()
            .find(|e| e.id == falsified.id)
            .unwrap();
        assert_eq!(updated_long.utility, 2);
        assert_eq!(updated_long.expansions, 1);
        assert_eq!(updated_long.exposures, 0);
        assert_eq!(updated_falsified.exposures, 1);

        // 6. Markdown LWW merge preserves V2 attributes losslessly
        let disk_md =
            fs::read_to_string(memory_file_path(&mem_root, Some("loop"), "decisions")).unwrap();
        let merged_md = merge_markdown_documents(&disk_md, "", "loop", "decisions");
        let (_, reparsed) = parse_markdown_document(&merged_md, "loop", "decisions");
        let reparsed_long = reparsed.iter().find(|e| e.id == long_entry.id).unwrap();
        assert_eq!(reparsed_long.utility, 2);
        assert_eq!(
            reparsed_long.summary.as_deref(),
            Some("SQLite WAL IMMEDIATE 事务锁规范")
        );
        assert_eq!(
            reparsed_long.paths,
            vec!["kernel/src/engine/store.rs".to_owned()]
        );
    }
    #[test]
    fn v2_self_heal_backfills_summaries_paths_and_decays_chronic_ignored_entries() {
        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");

        // 1. Long entry without explicit summary or paths, mentioning repo-relative paths.
        let long_text = "在 kernel/src/engine/store.rs 与 MonitorApp/Sources/Loop/MemoryView.swift 中落地双时态软失效与效用反馈闭环，确保读写锁严格串行化不丢数据";
        let e_heal = append_entry(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_h1"),
            long_text,
        )
        .unwrap();
        assert!(e_heal.summary.is_none());
        assert!(e_heal.paths.is_empty());

        // 2. Chronically ignored unexpanded entry (exposures >= 20, expansions == 0, utility == 0).
        let e_ignored = append_entry(
            &mem_root,
            Some("loop"),
            "research",
            "p620",
            None,
            "长期未被展开过的低相关探索笔记",
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &e_ignored.id, |e| {
            e.exposures = 22;
            e.expansions = 0;
            e.utility = 0;
        })
        .unwrap();

        // 3. [FALSIFIED] entry with high exposures must NEVER be decayed by self-heal.
        let e_falsified = append_entry(
            &mem_root,
            Some("loop"),
            "research",
            "p620",
            None,
            "[FALSIFIED] 在 store.rs 中跳过 WAL busy_timeout 会触发并发锁冲突",
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &e_falsified.id, |e| {
            e.exposures = 40;
            e.expansions = 0;
        })
        .unwrap();

        let report = self_heal_v2_entries(&mem_root, &["loop".to_owned()]).unwrap();
        assert_eq!(report.scanned_entries, 3);
        assert_eq!(report.summaries_backfilled, 2);
        assert!(report.paths_inferred >= 1);
        assert_eq!(report.decayed_invalidated, 1);

        let active = read_entries(&mem_root, Some("loop"), None, None, 20);
        assert_eq!(active.len(), 2);
        let healed = active.iter().find(|e| e.id == e_heal.id).unwrap();
        assert!(healed.summary.as_deref().is_some_and(|s| !s.is_empty()));
        assert!(
            healed
                .paths
                .iter()
                .any(|p| p.contains("kernel/src/engine/store.rs"))
        );
        assert!(
            healed
                .paths
                .iter()
                .any(|p| p.contains("MonitorApp/Sources/Loop/MemoryView.swift"))
        );
        assert!(active.iter().any(|e| e.id == e_falsified.id));

        // Ignored entry is soft-invalidated (auditable with include_invalidated=true) and restorable!
        let with_inv =
            read_entries_with_full_options(&mem_root, Some("loop"), None, None, 20, false, true);
        let inv = with_inv.iter().find(|e| e.id == e_ignored.id).unwrap();
        assert!(inv.is_invalidated());
        assert_eq!(inv.superseded_by.as_deref(), Some("auto:unexpanded-decay"));

        let restored = restore_entry(&mem_root, &e_ignored.id).unwrap();
        assert!(restored.is_active());
        assert_eq!(restored.exposures, 0);

        // Manual soft_invalidate_entry also round-trips cleanly.
        let manual_inv =
            soft_invalidate_entry(&mem_root, &e_ignored.id, Some("manual:v2-ui")).unwrap();
        assert!(manual_inv.is_invalidated());
        assert_eq!(manual_inv.superseded_by.as_deref(), Some("manual:v2-ui"));
    }

    #[test]
    fn dual_tier_lifecycle_update_with_meta_lww_roundtrip_and_smart_eviction() {
        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");
        let cap_root = crate::engine::capsules::capsules_root_for_memory_root(&mem_root);

        // 1. Tier normalization: episodic retained, durable -> None, [FALSIFIED] forced durable.
        let ep = append_entry_with_tier(
            &mem_root,
            Some("loop"),
            "research",
            "p620",
            Some("tsk_ep1"),
            "Stage 3 单轮消融实验：READY_FOR_GATE 样本外 Sharpe 1.82",
            Some("Stage 3 消融 READY_FOR_GATE"),
            vec!["experiments/stage3.toml".to_owned()],
            Some("episodic"),
        )
        .unwrap();
        assert!(ep.is_episodic());
        assert_eq!(ep.effective_tier(), "episodic");

        let falsified_ep = append_entry_with_tier(
            &mem_root,
            Some("loop"),
            "research",
            "p620",
            None,
            "[FALSIFIED] 在全局设置 CARGO_TARGET_DIR 会破坏跨项目构建隔离",
            None,
            Vec::new(),
            Some("episodic"),
        )
        .unwrap();
        assert!(!falsified_ep.is_episodic());
        assert_eq!(falsified_ep.effective_tier(), "durable");
        assert!(falsified_ep.tier.is_none());

        // 2. Markdown serialization + LWW merge + expand_memory_and_skills expose tier cleanly.
        let raw_md =
            fs::read_to_string(memory_file_path(&mem_root, Some("loop"), "research")).unwrap();
        assert!(raw_md.contains("tier=episodic"));
        let merged = merge_markdown_documents(&raw_md, "", "loop", "research");
        let (_, reparsed) = parse_markdown_document(&merged, "loop", "research");
        let ep_re = reparsed.iter().find(|e| e.id == ep.id).unwrap();
        assert!(ep_re.is_episodic());

        let expanded =
            expand_memory_and_skills(&mem_root, &cap_root, &[format!("m:{}", ep.id)], None)
                .unwrap();
        assert_eq!(expanded["items"][0]["tier"].as_str(), Some("episodic"));

        // 3. update_entry_with_meta updates text/summary/paths/tier in-place while keeping id & utility.
        mutate_entry_by_id(&mem_root, &ep.id, |e| e.utility = 3).unwrap();
        let promoted = update_entry_with_meta(
            &mem_root,
            &format!("m:{}", ep.id),
            Some("Stage 3 跨标的验证收敛为长期门禁契约：样本外 Sharpe >= 1.80"),
            Some("Stage 3 长期样本外门禁契约"),
            Some(vec!["kernel/src/engine/experiments.rs".to_owned()]),
            Some("durable"),
            Some("imac"),
        )
        .unwrap();
        assert_eq!(promoted.id, ep.id);
        assert_eq!(promoted.utility, 3);
        assert!(!promoted.is_episodic());
        assert_eq!(promoted.effective_tier(), "durable");
        assert_eq!(
            promoted.summary.as_deref(),
            Some("Stage 3 长期样本外门禁契约")
        );
        assert_eq!(
            promoted.paths,
            vec!["kernel/src/engine/experiments.rs".to_owned()]
        );

        // 4. Smart overflow eviction at MAX_ACTIVE_ENTRIES_PER_FILE (64):
        //    Seed 60 durable entries + 4 zero-utility episodic entries in `decisions`, then append 2 more durable entries.
        //    The 2 oldest zero-utility episodic entries must be evicted to archive/ before any durable entry.
        let mut episodic_ids = Vec::new();
        for idx in 0..4 {
            let e = append_entry_with_tier(
                &mem_root,
                Some("evict-proj"),
                "decisions",
                "imac",
                None,
                &format!("阶段性临时检查点记录编号 {idx:02}（utility=0 的 episodic 条目）"),
                None,
                Vec::new(),
                Some("episodic"),
            )
            .unwrap();
            episodic_ids.push(e.id);
        }
        let mut durable_ids = Vec::new();
        for idx in 0..60 {
            let d = append_entry_with_tier(
                &mem_root,
                Some("evict-proj"),
                "decisions",
                "imac",
                None,
                &format!("长效核心架构约束规则编号 {idx:02}（durable 条目应优先保留）"),
                None,
                Vec::new(),
                Some("durable"),
            )
            .unwrap();
            durable_ids.push(d.id);
        }
        for extra in 60..62 {
            let d = append_entry_with_tier(
                &mem_root,
                Some("evict-proj"),
                "decisions",
                "imac",
                None,
                &format!("新增溢出触发长效架构约束编号 {extra:02}"),
                None,
                Vec::new(),
                Some("durable"),
            )
            .unwrap();
            durable_ids.push(d.id);
        }

        let active_after = read_entries(&mem_root, Some("evict-proj"), Some("decisions"), None, 80);
        assert_eq!(active_after.len(), MAX_ACTIVE_ENTRIES_PER_FILE);
        let active_id_set: BTreeSet<&str> = active_after.iter().map(|e| e.id.as_str()).collect();
        for did in &durable_ids {
            assert!(
                active_id_set.contains(did.as_str()),
                "durable entry {did} should survive overflow eviction"
            );
        }
        let surviving_episodic = episodic_ids
            .iter()
            .filter(|eid| active_id_set.contains(eid.as_str()))
            .count();
        assert_eq!(surviving_episodic, 2);
    }

    #[test]
    fn ttl_self_heal_and_v2_l1_relevance_gate_enforce_decay_and_signal_to_noise() {
        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");
        let now_dt = DateTime::parse_from_rfc3339("2026-12-22T12:00:00Z")
            .unwrap()
            .with_timezone(&Utc);
        let eight_days_ago = "2026-12-13T10:00:00.000Z".to_owned();
        let sixteen_days_ago = "2026-12-05T10:00:00.000Z".to_owned();

        // 1. Stale episodic (> 7d, utility < 4) -> soft-invalidated as `auto:ttl-expired`.
        let stale_ep = append_entry_with_tier(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            None,
            "阶段验收检查点：上周单轮回归 HOLD 待观察",
            None,
            Vec::new(),
            Some("episodic"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &stale_ep.id, |e| {
            e.timestamp = eight_days_ago.clone();
            e.updated_at = eight_days_ago.clone();
            e.utility = 2;
        })
        .unwrap();

        // 2. High-utility episodic (> 7d, utility >= 4) -> survives TTL.
        let high_util_ep = append_entry_with_tier(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            None,
            "高频复用里程碑参数：经 4 次任务展开验证有效",
            None,
            Vec::new(),
            Some("episodic"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &high_util_ep.id, |e| {
            e.timestamp = eight_days_ago.clone();
            e.updated_at = eight_days_ago.clone();
            e.utility = 4;
        })
        .unwrap();

        // 3. Stale unexpanded research (> 14d, expansions == 0, utility <= 0) -> `auto:ttl-expired`.
        let stale_res = append_entry(
            &mem_root,
            Some("loop"),
            "research",
            "p620",
            None,
            "两周前一次未展开过的旧日志调研摘录",
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &stale_res.id, |e| {
            e.timestamp = sixteen_days_ago.clone();
            e.updated_at = sixteen_days_ago.clone();
        })
        .unwrap();

        let heal = self_heal_v2_entries_at(&mem_root, &["loop".to_owned()], now_dt).unwrap();
        assert_eq!(heal.decayed_invalidated, 2);

        let all_entries =
            read_entries_with_full_options(&mem_root, Some("loop"), None, None, 20, false, true);
        let stale_ep_re = all_entries.iter().find(|e| e.id == stale_ep.id).unwrap();
        assert!(stale_ep_re.is_invalidated());
        assert_eq!(
            stale_ep_re.superseded_by.as_deref(),
            Some("auto:ttl-expired")
        );
        let stale_res_re = all_entries.iter().find(|e| e.id == stale_res.id).unwrap();
        assert!(stale_res_re.is_invalidated());
        assert_eq!(
            stale_res_re.superseded_by.as_deref(),
            Some("auto:ttl-expired")
        );
        let high_ep_re = all_entries
            .iter()
            .find(|e| e.id == high_util_ep.id)
            .unwrap();
        assert!(high_ep_re.is_active());

        // 4. V2 L1 relevance gate (including capsule=None mode): matching path/query entry + high-utility
        //    general guardrail are exposed, while unrelated low-utility entry is excluded.
        let matched = append_entry_with_meta(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            None,
            "cruise.rs 三车道必须使用纯 Rust 沙箱只读工具核对源码现状",
            Some("cruise.rs 纯 Rust 只读查码契约"),
            vec!["kernel/src/engine/cruise.rs".to_owned()],
        )
        .unwrap();
        let unrelated = append_entry_with_meta(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            None,
            "配对二维码在深色模式下的圆角边距调优",
            Some("配对二维码深色圆角边距"),
            vec!["MonitorApp/Sources/Loop/PairingView.swift".to_owned()],
        )
        .unwrap();
        let general_guardrail = append_entry(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            None,
            "全仓禁止使用 git add -A，必须精确指定目标路径",
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &general_guardrail.id, |e| e.utility = 5).unwrap();

        let composed = compose_capsule_prompt_v2(
            &mem_root,
            Some("loop"),
            None,
            None,
            false,
            &[],
            "补齐 kernel/src/engine/cruise.rs 的只读探针单测",
            DEFAULT_MEMORY_INDEX_CHARS,
            Some("agy"),
            false,
        );
        assert!(composed.exposed_memory_ids.contains(&matched.id));
        assert!(composed.exposed_memory_ids.contains(&general_guardrail.id));
        assert!(!composed.exposed_memory_ids.contains(&unrelated.id));
    }

    #[test]
    fn passive_maintenance_preserves_updated_at_and_three_node_lww_merge_is_commutative() {
        let dir = tempfile::tempdir().unwrap();
        let node_a = dir.path().join("node_a");
        let node_b = dir.path().join("node_b");
        let node_c = dir.path().join("node_c");
        let cap_root_a = crate::engine::capsules::capsules_root_for_memory_root(&node_a);

        // Seed identical entry X (>48 chars, mentioning repo path, no explicit summary/paths) and tie-test entry W.
        let seeded_x = append_entry(
            &node_a,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_seed"),
            "在 kernel/src/engine/store.rs 中启用过时实验开关的旧阶段说明（后续将被节点 B 软失效且不得被被动计数复活）",
        )
        .unwrap();
        let seeded_z = append_entry(
            &node_a,
            Some("loop"),
            "decisions",
            "imac",
            None,
            "用于验证连续 16 次未展开曝光递增也不推进 updated_at 的参考条目",
        )
        .unwrap();
        let t0 = "2026-12-20T08:00:00.000Z".to_owned();
        mutate_entry_by_id(&node_a, &seeded_x.id, |e| {
            e.timestamp = t0.clone();
            e.updated_at = t0.clone();
        })
        .unwrap();
        mutate_entry_by_id(&node_a, &seeded_z.id, |e| {
            e.timestamp = t0.clone();
            e.updated_at = t0.clone();
        })
        .unwrap();

        let rel_path = "projects/loop/decisions.md";
        let initial_md = fs::read_to_string(node_a.join(rel_path)).unwrap();
        for peer in [&node_b, &node_c] {
            fs::create_dir_all(peer.join("projects/loop")).unwrap();
            fs::write(peer.join(rel_path), &initial_md).unwrap();
        }

        // 1. Node B soft-invalidates X at T1 > T0.
        let inv_b = soft_invalidate_entry(&node_b, &seeded_x.id, Some("m:replacement_id")).unwrap();
        assert!(inv_b.is_invalidated());
        assert!(compare_timestamps(inv_b.effective_updated_at(), &t0).is_gt());

        // 2. AFTER Node B invalidated X, Node A performs BOTH passive maintenance operations:
        //    - Unexpanded `exposures` increments on X (4 times, crossing `% 4 == 0`) and Z (16 times, crossing >= 12)
        //    - `self_heal_v2_entries` backfilling `summary` + `paths` on X
        for _ in 0..4 {
            settle_task_memory_feedback(
                &node_a,
                &cap_root_a,
                None,
                &[seeded_x.id.clone(), seeded_z.id.clone()],
                &[],
                &[],
                OutcomePolarity::Neutral,
            )
            .unwrap();
        }
        for _ in 0..12 {
            settle_task_memory_feedback(
                &node_a,
                &cap_root_a,
                None,
                std::slice::from_ref(&seeded_z.id),
                &[],
                &[],
                OutcomePolarity::Neutral,
            )
            .unwrap();
        }
        let heal_a = self_heal_v2_entries(&node_a, &["loop".to_owned()]).unwrap();
        assert!(heal_a.summaries_backfilled >= 1);
        assert!(heal_a.paths_inferred >= 1);

        let a_entries = read_entries_with_full_options(
            &node_a,
            Some("loop"),
            Some("decisions"),
            None,
            10,
            false,
            true,
        );
        let a_x = a_entries.iter().find(|e| e.id == seeded_x.id).unwrap();
        assert_eq!(a_x.exposures, 4);
        assert!(a_x.summary.is_some());
        assert!(!a_x.paths.is_empty());
        assert_eq!(
            a_x.effective_updated_at(),
            t0,
            "passive exposures + self-heal backfill must NOT advance updated_at"
        );
        // Before self-heal decayed Z (exposures=16 >= 12), verify another unexpanded feedback on a fresh entry never advances updated_at.
        let fresh_exp = append_entry(
            &node_a,
            Some("loop"),
            "research",
            "imac",
            None,
            "短条目曝光测试",
        )
        .unwrap();
        let fresh_t0 = fresh_exp.effective_updated_at().to_owned();
        for _ in 0..15 {
            settle_task_memory_feedback(
                &node_a,
                &cap_root_a,
                None,
                std::slice::from_ref(&fresh_exp.id),
                &[],
                &[],
                OutcomePolarity::Neutral,
            )
            .unwrap();
        }
        let fresh_after = read_entries(&node_a, Some("loop"), Some("research"), None, 10)
            .into_iter()
            .find(|e| e.id == fresh_exp.id)
            .unwrap();
        assert_eq!(fresh_after.exposures, 15);
        assert_eq!(fresh_after.effective_updated_at(), fresh_t0);

        // 3. Inject tie-breaking conflict entries on Node B and Node C with IDENTICAL `updated_at`
        //    differing in `invalidated_at`, `superseded_by`, `tier`, `summary`, and `paths`.
        let md_a = fs::read_to_string(node_a.join(rel_path)).unwrap();
        let mut md_b = fs::read_to_string(node_b.join(rel_path)).unwrap();
        let mut md_c = fs::read_to_string(node_c.join(rel_path)).unwrap();
        md_b.push_str(
            "<!-- loop-mem:id=tie_inv_0001 ts=2026-12-21T00:00:00.000Z updated_at=2026-12-21T01:00:00.000Z host=p620 task=- bucket=decisions invalidated_at=2026-12-21T00:59:00.000Z superseded_by=\"sup_alpha\" -->\n- **[2026-12-21 · p620]** 相同 updated_at 的软失效平局条目\n\n\
             <!-- loop-mem:id=tie_tier_002 ts=2026-12-21T00:00:00.000Z updated_at=2026-12-21T01:00:00.000Z host=p620 task=- bucket=decisions tier=episodic summary=\"摘要A\" paths=\"kernel/a.rs\" -->\n- **[2026-12-21 · p620]** 相同 updated_at 的层级平局条目\n\n",
        );
        md_c.push_str(
            "<!-- loop-mem:id=tie_inv_0001 ts=2026-12-21T00:00:00.000Z updated_at=2026-12-21T01:00:00.000Z host=p620 task=- bucket=decisions invalidated_at=2026-12-21T01:00:00.000Z superseded_by=\"sup_beta\" -->\n- **[2026-12-21 · p620]** 相同 updated_at 的软失效平局条目\n\n\
             <!-- loop-mem:id=tie_tier_002 ts=2026-12-21T00:00:00.000Z updated_at=2026-12-21T01:00:00.000Z host=p620 task=- bucket=decisions summary=\"摘要B\" paths=\"kernel/b.rs\" -->\n- **[2026-12-21 · p620]** 相同 updated_at 的层级平局条目\n\n",
        );

        // Pairwise commutativity across all pairs (A,B), (B,C), (A,C)
        let ab = merge_markdown_documents(&md_a, &md_b, "loop", "decisions");
        let ba = merge_markdown_documents(&md_b, &md_a, "loop", "decisions");
        assert_eq!(ab, ba, "merge(A, B) must equal merge(B, A)");

        let bc = merge_markdown_documents(&md_b, &md_c, "loop", "decisions");
        let cb = merge_markdown_documents(&md_c, &md_b, "loop", "decisions");
        assert_eq!(bc, cb, "merge(B, C) must equal merge(C, B)");

        let ac = merge_markdown_documents(&md_a, &md_c, "loop", "decisions");
        let ca = merge_markdown_documents(&md_c, &md_a, "loop", "decisions");
        assert_eq!(ac, ca, "merge(A, C) must equal merge(C, A)");

        // 3-node full permutation convergence: ((A+B)+C) == ((C+B)+A) == ((A+C)+B)
        let abc = merge_markdown_documents(&ab, &md_c, "loop", "decisions");
        let cba = merge_markdown_documents(&cb, &md_a, "loop", "decisions");
        let acb = merge_markdown_documents(&ac, &md_b, "loop", "decisions");
        assert_eq!(abc, cba);
        assert_eq!(abc, acb);

        // Verify X stayed invalidated in the converged 3-node document!
        let (_, final_entries) = parse_markdown_document(&abc, "loop", "decisions");
        let final_x = final_entries.iter().find(|e| e.id == seeded_x.id).unwrap();
        assert!(
            final_x.is_invalidated() && !final_x.is_active(),
            "Node B soft-invalidation must win over Node A passive exposures/self-heal"
        );
        assert_eq!(final_x.superseded_by.as_deref(), Some("m:replacement_id"));

        // Verify P2-8: compose_capsule_prompt_v2 with capsule == None (even with 0 memories and no FACTS.md)
        // round-trips 100% symmetrically through strip_injected_memory_prefix.
        let empty_mem = dir.path().join("empty_mem");
        let raw_user_prompt = "核对无胶囊且无 FACTS.md 场景下的 prompt 剥离对称性";
        let composed_empty = compose_capsule_prompt_v2(
            &empty_mem,
            Some("loop"),
            None,
            None,
            false,
            &[],
            raw_user_prompt,
            DEFAULT_MEMORY_INDEX_CHARS,
            Some("agy"),
            false,
        );
        assert_eq!(
            strip_injected_memory_prefix(&composed_empty.effective_prompt),
            raw_user_prompt
        );
        assert_eq!(
            strip_injected_memory_prefix(&format!("[User Task]\n{raw_user_prompt}")),
            raw_user_prompt
        );
    }

    #[test]
    fn overflow_eviction_protects_high_utility_entries_across_tiers() {
        let dir = tempfile::tempdir().unwrap();
        let mem_root = dir.path().join("memory");

        // Oldest high-utility episodic (utility = 4), oldest high-utility durable (utility = 5), and oldest [FALSIFIED]
        let high_ep = append_entry_with_tier(
            &mem_root,
            Some("tier-evict"),
            "decisions",
            "imac",
            None,
            "高价值 episodic 验证结论（utility=4 虽最旧也必须受保护）",
            None,
            Vec::new(),
            Some("episodic"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &high_ep.id, |e| {
            e.timestamp = "2026-12-01T00:00:00.000Z".to_owned();
            e.updated_at = "2026-12-01T00:00:00.000Z".to_owned();
            e.utility = 4;
        })
        .unwrap();

        let high_dur = append_entry_with_tier(
            &mem_root,
            Some("tier-evict"),
            "decisions",
            "imac",
            None,
            "高价值 durable 核心护栏（utility=5 虽最旧也必须受保护）",
            None,
            Vec::new(),
            Some("durable"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &high_dur.id, |e| {
            e.timestamp = "2026-12-01T00:01:00.000Z".to_owned();
            e.updated_at = "2026-12-01T00:01:00.000Z".to_owned();
            e.utility = 5;
        })
        .unwrap();

        let falsified = append_entry_with_tier(
            &mem_root,
            Some("tier-evict"),
            "decisions",
            "p620",
            None,
            "[FALSIFIED] 证伪死路护栏永远排在溢出淘汰最后一档",
            None,
            Vec::new(),
            Some("durable"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &falsified.id, |e| {
            e.timestamp = "2026-12-01T00:02:00.000Z".to_owned();
            e.updated_at = "2026-12-01T00:02:00.000Z".to_owned();
        })
        .unwrap();

        // Next 4 entries represent the 4 lower eviction buckets (with newer timestamps than utility>=4!):
        // Bucket 1: utility <= 0 episodic
        let b1_zero_ep = append_entry_with_tier(
            &mem_root,
            Some("tier-evict"),
            "decisions",
            "imac",
            None,
            "待淘汰第1顺位：utility=0 的 episodic 条目",
            None,
            Vec::new(),
            Some("episodic"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &b1_zero_ep.id, |e| {
            e.timestamp = "2026-12-15T00:00:00.000Z".to_owned();
            e.updated_at = "2026-12-15T00:00:00.000Z".to_owned();
            e.utility = 0;
        })
        .unwrap();

        // Bucket 2: utility <= 0 durable
        let b2_zero_dur = append_entry_with_tier(
            &mem_root,
            Some("tier-evict"),
            "decisions",
            "imac",
            None,
            "待淘汰第2顺位：utility=0 的 durable 条目",
            None,
            Vec::new(),
            Some("durable"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &b2_zero_dur.id, |e| {
            e.timestamp = "2026-12-16T00:00:00.000Z".to_owned();
            e.updated_at = "2026-12-16T00:00:00.000Z".to_owned();
            e.utility = 0;
        })
        .unwrap();

        // Bucket 3: utility 1..=3 episodic
        let b3_mid_ep = append_entry_with_tier(
            &mem_root,
            Some("tier-evict"),
            "decisions",
            "imac",
            None,
            "待淘汰第3顺位：utility=2 的 episodic 条目",
            None,
            Vec::new(),
            Some("episodic"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &b3_mid_ep.id, |e| {
            e.timestamp = "2026-12-17T00:00:00.000Z".to_owned();
            e.updated_at = "2026-12-17T00:00:00.000Z".to_owned();
            e.utility = 2;
        })
        .unwrap();

        // Bucket 4: utility 1..=3 durable (oldest among bucket-4 fillers)
        let b4_mid_dur = append_entry_with_tier(
            &mem_root,
            Some("tier-evict"),
            "decisions",
            "imac",
            None,
            "待淘汰第4顺位：utility=2 的最旧 durable 条目",
            None,
            Vec::new(),
            Some("durable"),
        )
        .unwrap();
        mutate_entry_by_id(&mem_root, &b4_mid_dur.id, |e| {
            e.timestamp = "2026-12-18T00:00:00.000Z".to_owned();
            e.updated_at = "2026-12-18T00:00:00.000Z".to_owned();
            e.utility = 2;
        })
        .unwrap();

        // Fill remaining 57 slots (total = 7 + 57 = 64) with newer utility=3 durable entries.
        for idx in 0..57 {
            let filler = append_entry_with_tier(
                &mem_root,
                Some("tier-evict"),
                "decisions",
                "imac",
                None,
                &format!("填充活跃池的较新 durable 条目编号 {idx:02}（utility=3）"),
                None,
                Vec::new(),
                Some("durable"),
            )
            .unwrap();
            mutate_entry_by_id(&mem_root, &filler.id, |e| {
                let ts = format!("2026-12-19T00:{:02}:00.000Z", idx % 60);
                e.timestamp = ts.clone();
                e.updated_at = ts;
                e.utility = 3;
            })
            .unwrap();
        }
        assert_eq!(
            read_entries(&mem_root, Some("tier-evict"), Some("decisions"), None, 80).len(),
            MAX_ACTIVE_ENTRIES_PER_FILE
        );

        // Trigger 4 sequential overflows and verify exact eviction progression: b1 -> b2 -> b3 -> b4,
        // while `high_ep` (utility=4), `high_dur` (utility=5), and `falsified` all remain active!
        for (step, expected_evicted) in [
            (1, &b1_zero_ep.id),
            (2, &b2_zero_dur.id),
            (3, &b3_mid_ep.id),
            (4, &b4_mid_dur.id),
        ] {
            let added = append_entry_with_tier(
                &mem_root,
                Some("tier-evict"),
                "decisions",
                "imac",
                None,
                &format!("触发第 {step} 次溢出的新增高价值条目"),
                None,
                Vec::new(),
                Some("durable"),
            )
            .unwrap();
            mutate_entry_by_id(&mem_root, &added.id, |e| e.utility = 4).unwrap();

            let active = read_entries(&mem_root, Some("tier-evict"), Some("decisions"), None, 80);
            let ids: BTreeSet<&str> = active.iter().map(|e| e.id.as_str()).collect();
            assert_eq!(active.len(), MAX_ACTIVE_ENTRIES_PER_FILE);
            assert!(
                !ids.contains(expected_evicted.as_str()),
                "step {step} expected {expected_evicted} to be evicted"
            );
            assert!(ids.contains(high_ep.id.as_str()));
            assert!(ids.contains(high_dur.id.as_str()));
            assert!(ids.contains(falsified.id.as_str()));
        }
    }

    #[test]
    fn merge_markdown_stdin_json_propagates_capsule_ledger_errors_and_merges_valid_ledgers() {
        let dir = tempfile::tempdir().unwrap();
        let hub_mem = dir.path().join("hub/memory");
        let hub_caps = crate::engine::capsules::capsules_root_for_memory_root(&hub_mem);

        // 1. Empty incoming ledgers (when capsule sync is requested) succeeds without false error.
        let mut empty_ledger_wire = BTreeMap::new();
        empty_ledger_wire.insert(CAPSULE_SYNC_MANIFEST_KEY.to_owned(), "{}".to_owned());
        let empty_resp: BTreeMap<String, String> = serde_json::from_str(
            &merge_markdown_stdin_json(
                &hub_mem,
                &serde_json::to_string(&empty_ledger_wire).unwrap(),
            )
            .unwrap(),
        )
        .unwrap();
        assert!(
            empty_resp
                .keys()
                .all(|k| !k.starts_with("__capsule_ledger__/"))
        );

        // 2. Corrupt `__capsule_ledger__/<slug>` and `__capsule_ledger__/<slug>.json` payloads fail fast with `Err`.
        for bad_key in [
            "__capsule_ledger__/loop-dev",
            "__capsule_ledger__/loop-dev.json",
        ] {
            let mut corrupt_wire = BTreeMap::new();
            corrupt_wire.insert(bad_key.to_owned(), "{corrupt-ledger-json".to_owned());
            let err =
                merge_markdown_stdin_json(&hub_mem, &serde_json::to_string(&corrupt_wire).unwrap())
                    .expect_err(
                        "corrupt capsule ledger JSON must return Err instead of silent drop",
                    );
            assert!(
                err.contains("CAPSULE_LEDGER_DECODE"),
                "unexpected error for {bad_key}: {err}"
            );
        }
        assert!(!hub_caps.join("ledgers/loop-dev.json").exists());

        // 3. Unsafe traversal key under `__capsule_ledger__/` also fails fast.
        let mut traversal_wire = BTreeMap::new();
        traversal_wire.insert(
            "__capsule_ledger__/../escape.json".to_owned(),
            r#"{"capsule_id":"escape"}"#.to_owned(),
        );
        let trav_err =
            merge_markdown_stdin_json(&hub_mem, &serde_json::to_string(&traversal_wire).unwrap())
                .expect_err("unsafe ledger filename must return Err");
        assert!(trav_err.contains("CAPSULE_LEDGER_FILENAME_INVALID"));

        // 4. Valid ledger payload merges and persists cleanly.
        let valid_ledger = crate::engine::capsules::CapsuleLedger {
            capsule_id: "loop-dev".to_owned(),
            active_goal: "清零跨节点台账合并吞错".to_owned(),
            verified_artifacts: vec!["memory.rs".to_owned()],
            open_blockers: Vec::new(),
            next_step: Some("运行 check.sh".to_owned()),
            last_task_ref: Some("tsk_ledger_ok".to_owned()),
            updated_at: "2026-12-24T00:00:00Z".to_owned(),
        };
        let mut valid_wire = BTreeMap::new();
        valid_wire.insert(
            "__capsule_ledger__/loop-dev.json".to_owned(),
            serde_json::to_string(&valid_ledger).unwrap(),
        );
        let valid_resp: BTreeMap<String, String> = serde_json::from_str(
            &merge_markdown_stdin_json(&hub_mem, &serde_json::to_string(&valid_wire).unwrap())
                .unwrap(),
        )
        .unwrap();
        assert!(valid_resp.contains_key("__capsule_ledger__/loop-dev.json"));
        let persisted = crate::engine::capsules::load_capsule_ledger(&hub_caps, "loop-dev")
            .unwrap()
            .expect("valid ledger persisted");
        assert_eq!(persisted.active_goal, "清零跨节点台账合并吞错");

        // 5. Write failure (e.g. `ledgers` path obstructed by a regular file) propagates `Err`.
        let broken_mem = dir.path().join("broken/memory");
        let broken_caps = crate::engine::capsules::capsules_root_for_memory_root(&broken_mem);
        fs::create_dir_all(&broken_caps).unwrap();
        fs::write(broken_caps.join("ledgers"), "not-a-directory").unwrap();
        let write_err =
            merge_markdown_stdin_json(&broken_mem, &serde_json::to_string(&valid_wire).unwrap())
                .expect_err("ledger directory/write failure must propagate Err");
        assert!(
            write_err.contains("CAPSULE_LEDGER_DIR") || write_err.contains("CAPSULE_DIR_CREATE"),
            "unexpected write failure error: {write_err}"
        );
    }

    #[test]
    fn merge_markdown_stdin_json_canonicalizes_case_keys_and_skips_local_invalid_ledgers() {
        let dir = tempfile::tempdir().unwrap();
        let hub_mem = dir.path().join("hub/memory");
        let hub_caps = crate::engine::capsules::capsules_root_for_memory_root(&hub_mem);
        let ledgers_dir = hub_caps.join("ledgers");
        fs::create_dir_all(&ledgers_dir).unwrap();

        // Seed stray local `auto.json` and non-canonical `Old-Mixed.json` on hub disk.
        let stray_auto = crate::engine::capsules::CapsuleLedger {
            capsule_id: "auto".to_owned(),
            active_goal: "stray auto".to_owned(),
            updated_at: "2026-12-20T00:00:00Z".to_owned(),
            ..Default::default()
        };
        fs::write(
            ledgers_dir.join("auto.json"),
            serde_json::to_string(&stray_auto).unwrap(),
        )
        .unwrap();

        // Incoming mixed-case keys converge to `<slug>.json` with LWW preserved across case collisions.
        let newer_upper = crate::engine::capsules::CapsuleLedger {
            capsule_id: "Loop-Dev".to_owned(),
            active_goal: "大写键收敛为规范小写".to_owned(),
            updated_at: "2026-12-25T00:00:00Z".to_owned(),
            ..Default::default()
        };
        let older_lower = crate::engine::capsules::CapsuleLedger {
            capsule_id: "loop-dev".to_owned(),
            active_goal: "旧版本不应覆盖较新大写键".to_owned(),
            updated_at: "2026-12-24T00:00:00Z".to_owned(),
            ..Default::default()
        };
        let mut wire = BTreeMap::new();
        wire.insert(CAPSULE_SYNC_MANIFEST_KEY.to_owned(), "{}".to_owned());
        wire.insert(
            "__capsule_ledger__/Loop-Dev.json".to_owned(),
            serde_json::to_string(&newer_upper).unwrap(),
        );
        wire.insert(
            "__capsule_ledger__/loop-dev.json".to_owned(),
            serde_json::to_string(&older_lower).unwrap(),
        );

        let resp: BTreeMap<String, String> = serde_json::from_str(
            &merge_markdown_stdin_json(&hub_mem, &serde_json::to_string(&wire).unwrap()).unwrap(),
        )
        .unwrap();
        assert!(resp.contains_key("__capsule_ledger__/loop-dev.json"));
        assert!(!resp.contains_key("__capsule_ledger__/Loop-Dev.json"));
        assert!(!resp.contains_key("__capsule_ledger__/auto.json"));

        let persisted = crate::engine::capsules::load_capsule_ledger(&hub_caps, "loop-dev")
            .unwrap()
            .unwrap();
        assert_eq!(persisted.active_goal, "大写键收敛为规范小写");

        // Reserved `Auto.json` is rejected with `CAPSULE_LEDGER_ID_INVALID`.
        let mut reserved_wire = BTreeMap::new();
        reserved_wire.insert(
            "__capsule_ledger__/Auto.json".to_owned(),
            serde_json::to_string(&stray_auto).unwrap(),
        );
        let reserved_err =
            merge_markdown_stdin_json(&hub_mem, &serde_json::to_string(&reserved_wire).unwrap())
                .expect_err("Auto.json must be rejected");
        assert!(reserved_err.contains("CAPSULE_LEDGER_ID_INVALID"));
    }

    #[test]
    fn workspace_layout_injects_even_without_facts_md_and_strips_cleanly() {
        let tmp = tempfile::tempdir().unwrap();
        let mem_root = tmp.path().join("memory");
        let repo = tmp.path().join("orion-microfm");
        fs::create_dir_all(repo.join("train-v04/orion_microfm")).unwrap();
        fs::write(repo.join("Cargo.toml"), "[workspace]\n").unwrap();

        let composed = compose_capsule_prompt_v2(
            &mem_root,
            Some("orion-microfm"),
            Some(&repo),
            None,
            false,
            &[],
            "对齐 v0.5 跨截面特征",
            DEFAULT_PROMPT_MEMORY_CHARS,
            Some("agy"),
            false,
        );
        assert!(
            composed.effective_prompt.contains(WORKSPACE_LAYOUT_HEADER),
            "got: {}",
            composed.effective_prompt
        );
        assert!(
            composed
                .effective_prompt
                .contains("train-v04/ (orion_microfm/)"),
            "got: {}",
            composed.effective_prompt
        );
        assert_eq!(
            strip_injected_memory_prefix(&composed.effective_prompt),
            "对齐 v0.5 跨截面特征"
        );
    }
}
