//! Passive experiment ledger helpers: git provenance capture, metric
//! extraction, cross-run diffing and compact Markdown/JSON rendering.
//!
//! Nothing here writes to SQLite or blocks an agent run. Every probe is
//! best-effort so exploratory runs work identically with or without git or
//! structured metrics.

use crate::engine::model;
use serde::Deserialize;
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
    process::Command,
};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GitSnapshot {
    pub sha: Option<String>,
    pub branch: Option<String>,
    pub dirty: Option<bool>,
}

/// Best-effort git provenance capture for `cwd`. Returns empty fields outside
/// a git repository or when `git` is unavailable.
pub fn capture_git_snapshot(cwd: &Path) -> GitSnapshot {
    let sha = git_output(cwd, &["rev-parse", "--short=12", "HEAD"]);
    if sha.is_none() {
        return GitSnapshot::default();
    }
    let branch =
        git_output(cwd, &["rev-parse", "--abbrev-ref", "HEAD"]).filter(|value| value != "HEAD");
    let dirty = Command::new("git")
        .arg("-C")
        .arg(cwd)
        .args(["status", "--porcelain", "--untracked-files=no"])
        .output()
        .ok()
        .filter(|output| output.status.success())
        .map(|output| !String::from_utf8_lossy(&output.stdout).trim().is_empty());
    GitSnapshot { sha, branch, dirty }
}

fn git_output(cwd: &Path, args: &[&str]) -> Option<String> {
    let output = Command::new("git")
        .arg("-C")
        .arg(cwd)
        .args(args)
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    (!text.is_empty()).then_some(text)
}

/// Return true when a job/command represents a strategy experiment, backtest,
/// replay, sweep or model training run rather than a generic build/shell/ops
/// command (`cargo build`, `rustc`, `jq`, `pi`, etc.).
pub fn is_experiment_command(name: &str, command: &str, params_json: Option<&str>) -> bool {
    if let Some(raw) = params_json
        && let Ok(val) = serde_json::from_str::<Value>(raw)
        && val
            .get("kind")
            .and_then(Value::as_str)
            .is_some_and(|k| k.eq_ignore_ascii_case("experiment"))
    {
        return true;
    }
    let trimmed_cmd = command.trim();
    let first_tok = trimmed_cmd.split_whitespace().next().unwrap_or("");
    let exe_base = Path::new(first_tok)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(first_tok)
        .to_ascii_lowercase();
    let second_tok = trimmed_cmd
        .split_whitespace()
        .nth(1)
        .unwrap_or("")
        .to_ascii_lowercase();

    // Compilers, build tools, VCS, shell utilities and agent harnesses are
    // never experiments even if their cwd or arguments mention a strategy name.
    if matches!(
        exe_base.as_str(),
        "rustc"
            | "cc"
            | "clang"
            | "gcc"
            | "ld"
            | "lld"
            | "jq"
            | "rg"
            | "grep"
            | "find"
            | "tar"
            | "gzip"
            | "zstd"
            | "rsync"
            | "scp"
            | "cp"
            | "mv"
            | "rm"
            | "git"
            | "pi"
            | "claude"
            | "agy"
            | "swift"
            | "xcodebuild"
            | "make"
            | "cmake"
            | "ninja"
            | "sccache"
    ) {
        return false;
    }
    if exe_base == "cargo"
        && matches!(
            second_tok.as_str(),
            "build" | "check" | "test" | "clippy" | "fmt" | "doc" | "clean" | "fetch" | "update"
        )
    {
        return false;
    }

    let haystack = format!("{name} {command}").to_ascii_lowercase();
    for needle in [
        "hft-replay",
        "hft_replay",
        "orion-sim",
        "orion-backtest",
        "flywheel_cli",
        "backtest",
        "toxshield",
        "leadmm",
        "tailmr",
        "scratch-mm",
        "twin-mm",
        "regime-x",
        "universe59",
        "sweep",
        "arena",
    ] {
        if haystack.contains(needle) {
            return true;
        }
    }
    false
}

/// Zero-friction strategy tag inference when the caller omits `--tag`.
pub fn infer_strategy_tag(name: &str, command: &str, cwd: &str) -> Option<String> {
    if !is_experiment_command(name, command, None) {
        return None;
    }
    let haystack = format!("{name} {command} {cwd}").to_ascii_lowercase();
    for (needle, tag) in [
        ("toxshield", "toxshield"),
        ("leadmm", "leadmm"),
        ("pulse", "pulse"),
        ("offhours", "offhours"),
        ("universe59", "universe59"),
        ("regime", "regime-x"),
        ("tailmr", "tailmr"),
        ("scratch-mm", "scratch-mm"),
        ("twin-mm", "twin-mm"),
        ("hft-replay", "hft-replay"),
        ("orion-sim", "orion-sim"),
        ("orion-backtest", "orion-backtest"),
    ] {
        if haystack.contains(needle) {
            return Some(tag.to_owned());
        }
    }
    let fallback = name.trim();
    (!fallback.is_empty() && fallback.len() <= 32).then(|| fallback.to_owned())
}

/// Flatten nested JSON objects into dotted scalar keys (e.g. `lat_2_5ms.boot_p05`).
pub fn flatten_numeric_metrics(value: &Value) -> BTreeMap<String, f64> {
    let mut out = BTreeMap::new();
    flatten_numeric_into("", value, &mut out);
    out
}

fn flatten_numeric_into(prefix: &str, value: &Value, out: &mut BTreeMap<String, f64>) {
    match value {
        Value::Number(num) => {
            if let Some(v) = num.as_f64()
                && v.is_finite()
                && !prefix.is_empty()
            {
                out.insert(prefix.to_owned(), v);
            }
        }
        Value::Object(map) => {
            for (k, v) in map {
                let next = if prefix.is_empty() {
                    k.clone()
                } else {
                    format!("{prefix}.{k}")
                };
                flatten_numeric_into(&next, v, out);
            }
        }
        _ => {}
    }
}

/// Extract a numeric metric by exact key, dotted path, or case-insensitive suffix.
pub fn extract_metric(metrics_json: Option<&str>, key: &str) -> Option<f64> {
    let raw = metrics_json?.trim();
    if raw.is_empty() {
        return None;
    }
    let parsed: Value = serde_json::from_str(raw).ok()?;
    let flat = flatten_numeric_metrics(&parsed);
    if let Some(&v) = flat.get(key) {
        return Some(v);
    }
    let needle = key.trim().to_ascii_lowercase();
    if let Some((_, &v)) = flat.iter().find(|(k, _)| k.to_ascii_lowercase() == needle) {
        return Some(v);
    }
    let suffix = format!(".{needle}");
    flat.iter()
        .find(|(k, _)| k.to_ascii_lowercase().ends_with(&suffix))
        .map(|(_, &v)| v)
}

pub fn experiment_json(row: &model::ExperimentRow) -> Value {
    json!({
        "exp_ref": row.exp_ref,
        "job_ref": row.job_ref,
        "task_ref": row.task_ref,
        "workspace": row.workspace,
        "project": row.project,
        "name": row.name,
        "strategy_tag": row.strategy_tag,
        "hypothesis": row.hypothesis,
        "command": row.command,
        "cwd": row.cwd,
        "git_sha": row.git_sha,
        "git_branch": row.git_branch,
        "git_dirty": row.git_dirty,
        "state": row.state,
        "exit_code": row.exit_code,
        "duration_seconds": row.duration_seconds,
        "params": row
            .params_json
            .as_deref()
            .and_then(|v| serde_json::from_str::<Value>(v).ok()),
        "metrics": row
            .metrics_json
            .as_deref()
            .and_then(|v| serde_json::from_str::<Value>(v).ok()),
        "artifacts": row
            .artifacts_json
            .as_deref()
            .and_then(|v| serde_json::from_str::<Value>(v).ok()),
        "verdict": row.verdict,
        "verdict_note": row.verdict_note,
        "created_at": row.created_at,
        "updated_at": row.updated_at,
        "completed_at": row.completed_at,
    })
}

/// Structured comparison between baseline experiment `a` and candidate `b`.
pub fn compare_json(a: &model::ExperimentRow, b: &model::ExperimentRow) -> Value {
    let params_a = parse_object(a.params_json.as_deref());
    let params_b = parse_object(b.params_json.as_deref());
    let mut all_param_keys = BTreeSet::new();
    all_param_keys.extend(params_a.keys().cloned());
    all_param_keys.extend(params_b.keys().cloned());

    let mut params_diff = Map::new();
    for key in all_param_keys {
        let va = params_a.get(&key);
        let vb = params_b.get(&key);
        if va != vb {
            params_diff.insert(
                key,
                json!({
                    "a": va.cloned().unwrap_or(Value::Null),
                    "b": vb.cloned().unwrap_or(Value::Null),
                }),
            );
        }
    }

    let metrics_a = a
        .metrics_json
        .as_deref()
        .and_then(|v| serde_json::from_str::<Value>(v).ok())
        .map(|v| flatten_numeric_metrics(&v))
        .unwrap_or_default();
    let metrics_b = b
        .metrics_json
        .as_deref()
        .and_then(|v| serde_json::from_str::<Value>(v).ok())
        .map(|v| flatten_numeric_metrics(&v))
        .unwrap_or_default();

    let mut all_metric_keys = BTreeSet::new();
    all_metric_keys.extend(metrics_a.keys().cloned());
    all_metric_keys.extend(metrics_b.keys().cloned());

    let mut metrics_delta = Vec::new();
    for key in all_metric_keys {
        let va = metrics_a.get(&key).copied();
        let vb = metrics_b.get(&key).copied();
        let delta = match (va, vb) {
            (Some(x), Some(y)) => Some(y - x),
            _ => None,
        };
        let pct_change = match (va, delta) {
            (Some(x), Some(d)) if x.abs() > 1e-12 => Some(d / x.abs() * 100.0),
            _ => None,
        };
        metrics_delta.push(json!({
            "metric": key,
            "a": va,
            "b": vb,
            "delta": delta,
            "pct_change": pct_change,
        }));
    }

    json!({
        "a": {
            "exp_ref": a.exp_ref,
            "job_ref": a.job_ref,
            "name": a.name,
            "git_sha": a.git_sha,
            "git_dirty": a.git_dirty,
            "verdict": a.verdict,
        },
        "b": {
            "exp_ref": b.exp_ref,
            "job_ref": b.job_ref,
            "name": b.name,
            "git_sha": b.git_sha,
            "git_dirty": b.git_dirty,
            "verdict": b.verdict,
        },
        "git_same": a.git_sha.is_some() && a.git_sha == b.git_sha,
        "params_diff": Value::Object(params_diff),
        "metrics_delta": Value::Array(metrics_delta),
    })
}

/// Compact Markdown table for `loop-job exp list` (pairs with MonitorApp's
/// interactive sortable table & chart view).
pub fn render_list_markdown(rows: &[model::ExperimentRow], sort_metric: Option<&str>) -> String {
    if rows.is_empty() {
        return "No experiments recorded.\n".to_owned();
    }
    let metric_cols = pick_summary_metric_columns(rows, sort_metric);
    let mut out = String::new();
    out.push_str("| Exp | Name | Tag | Git | State | Verdict | Dur |");
    for col in &metric_cols {
        out.push_str(&format!(" {col} |"));
    }
    out.push_str(" Note |\n|---|---|---|---|---|---|---|");
    for _ in &metric_cols {
        out.push_str("---|");
    }
    out.push_str("---|\n");

    for row in rows {
        let short_exp = row.exp_ref.chars().take(12).collect::<String>();
        let tag = row.strategy_tag.as_deref().unwrap_or("-");
        let git = match (row.git_sha.as_deref(), row.git_dirty) {
            (Some(sha), Some(true)) => format!("{}*", &sha[..sha.len().min(7)]),
            (Some(sha), _) => sha[..sha.len().min(7)].to_owned(),
            _ => "-".to_owned(),
        };
        let dur = row
            .duration_seconds
            .map(|s| format!("{s}s"))
            .unwrap_or_else(|| "-".to_owned());
        out.push_str(&format!(
            "| `{}` | {} | {} | `{}` | {} | {} | {} |",
            short_exp,
            escape_md(&row.name),
            escape_md(tag),
            git,
            row.state,
            row.verdict,
            dur
        ));
        for col in &metric_cols {
            let cell = extract_metric(row.metrics_json.as_deref(), col)
                .map(|v| format_metric_value(col, v))
                .unwrap_or_else(|| "-".to_owned());
            out.push_str(&format!(" {cell} |"));
        }
        let note = row
            .verdict_note
            .as_deref()
            .or(row.hypothesis.as_deref())
            .unwrap_or("-");
        out.push_str(&format!(" {} |\n", escape_md(&truncate_chars(note, 48))));
    }
    out
}

/// Compact Markdown comparison report for `loop-job exp compare`.
pub fn render_compare_markdown(a: &model::ExperimentRow, b: &model::ExperimentRow) -> String {
    let cmp = compare_json(a, b);
    let mut out = String::new();
    out.push_str(&format!(
        "Compare `{}` ({}) vs `{}` ({})\n",
        a.exp_ref, a.name, b.exp_ref, b.name
    ));
    out.push_str(&format!(
        "Git: `{}` vs `{}` ({})\n\n",
        a.git_sha.as_deref().unwrap_or("-"),
        b.git_sha.as_deref().unwrap_or("-"),
        if cmp["git_same"].as_bool() == Some(true) {
            "same commit"
        } else {
            "different commit"
        }
    ));

    if let Some(params) = cmp["params_diff"].as_object()
        && !params.is_empty()
    {
        out.push_str("| Param | A | B |\n|---|---|---|\n");
        for (k, v) in params {
            out.push_str(&format!(
                "| `{}` | {} | {} |\n",
                escape_md(k),
                escape_md(&compact_value(&v["a"])),
                escape_md(&compact_value(&v["b"]))
            ));
        }
        out.push('\n');
    }

    if let Some(deltas) = cmp["metrics_delta"].as_array()
        && !deltas.is_empty()
    {
        out.push_str("| Metric | A | B | Delta |\n|---|---|---|---|\n");
        for item in deltas {
            let key = item["metric"].as_str().unwrap_or("-");
            let va = item["a"]
                .as_f64()
                .map(|v| format_metric_value(key, v))
                .unwrap_or_else(|| "-".to_owned());
            let vb = item["b"]
                .as_f64()
                .map(|v| format_metric_value(key, v))
                .unwrap_or_else(|| "-".to_owned());
            let vd = item["delta"]
                .as_f64()
                .map(|v| format_signed_delta(key, v))
                .unwrap_or_else(|| "-".to_owned());
            out.push_str(&format!(
                "| `{}` | {} | {} | {} |\n",
                escape_md(key),
                va,
                vb,
                vd
            ));
        }
    }
    out
}

fn pick_summary_metric_columns(
    rows: &[model::ExperimentRow],
    sort_metric: Option<&str>,
) -> Vec<String> {
    let mut cols = Vec::new();
    if let Some(sort) = sort_metric.map(str::trim).filter(|s| !s.is_empty()) {
        cols.push(sort.to_owned());
    }
    // Priority ORION HFT / quant columns when present in the result set.
    let preferred = [
        "net_bp",
        "net_usd",
        "boot_p05",
        "boot_p5",
        "sharpe",
        "inflight_pct",
        "max_dd",
        "fills",
        "maker_pct",
    ];
    let mut seen_keys = BTreeSet::new();
    for row in rows {
        if let Some(raw) = row.metrics_json.as_deref()
            && let Ok(val) = serde_json::from_str::<Value>(raw)
        {
            for key in flatten_numeric_metrics(&val).into_keys() {
                seen_keys.insert(key);
            }
        }
    }
    for pref in preferred {
        if cols.len() >= 4 {
            break;
        }
        if let Some(found) = seen_keys.iter().find(|k| {
            k.eq_ignore_ascii_case(pref) || k.to_ascii_lowercase().ends_with(&format!(".{pref}"))
        }) && !cols.contains(found)
        {
            cols.push(found.clone());
        }
    }
    for key in seen_keys {
        if cols.len() >= 4 {
            break;
        }
        if !cols.contains(&key) {
            cols.push(key);
        }
    }
    cols
}

fn format_metric_value(key: &str, value: f64) -> String {
    let lower = key.to_ascii_lowercase();
    if lower.contains("bp") {
        format!("{value:+.2} bp")
    } else if lower.contains("pct") || lower.contains("rate") {
        format!("{value:.1}%")
    } else if lower.contains("usd") || lower.contains("pnl") {
        if value >= 0.0 {
            format!("+${value:.2}")
        } else {
            format!("-${:.2}", value.abs())
        }
    } else if (value.fract()).abs() < 1e-9 && value.abs() < 1e12 {
        format!("{}", value.round() as i64)
    } else {
        format!("{value:.3}")
    }
}

fn format_signed_delta(key: &str, value: f64) -> String {
    let lower = key.to_ascii_lowercase();
    if lower.contains("bp") {
        format!("{value:+.2} bp")
    } else if lower.contains("pct") || lower.contains("rate") {
        format!("{value:+.1}%")
    } else if lower.contains("usd") || lower.contains("pnl") {
        if value >= 0.0 {
            format!("+${value:.2}")
        } else {
            format!("-${:.2}", value.abs())
        }
    } else if (value.fract()).abs() < 1e-9 && value.abs() < 1e12 {
        format!("{:+}", value.round() as i64)
    } else {
        format!("{value:+.3}")
    }
}

fn parse_object(raw: Option<&str>) -> Map<String, Value> {
    raw.and_then(|s| serde_json::from_str::<Value>(s).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

fn compact_value(v: &Value) -> String {
    match v {
        Value::Null => "-".to_owned(),
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

fn escape_md(text: &str) -> String {
    text.replace('|', "\\|").replace('\n', " ")
}

fn truncate_chars(text: &str, limit: usize) -> String {
    let mut out = String::new();
    for (idx, ch) in text.chars().enumerate() {
        if idx >= limit {
            out.push('…');
            break;
        }
        out.push(ch);
    }
    out
}

#[derive(Clone, Debug, Deserialize)]
struct GatesFile {
    #[serde(default)]
    gate: Vec<GateRule>,
}

/// One repo-local advisory gate rule from `.loop/gates.toml`.
#[derive(Clone, Debug, Deserialize, PartialEq)]
pub struct GateRule {
    pub name: String,
    pub metric: String,
    pub op: String,
    pub value: f64,
    #[serde(default)]
    pub tag: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GateOutcome {
    Pass,
    Fail,
    Missing,
}

impl GateOutcome {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Pass => "PASS",
            Self::Fail => "FAIL",
            Self::Missing => "MISSING",
        }
    }
}

#[derive(Clone, Debug)]
pub struct GateCheckResult {
    pub name: String,
    pub metric: String,
    pub op: String,
    pub threshold: f64,
    pub actual: Option<f64>,
    pub outcome: GateOutcome,
}

#[derive(Clone, Debug)]
pub struct GateReport {
    pub source_path: String,
    pub status: &'static str,
    pub passed: usize,
    pub failed: usize,
    pub missing: usize,
    pub checks: Vec<GateCheckResult>,
}

impl GateReport {
    pub fn summary_line(&self) -> String {
        let total = self.checks.len();
        let details = self
            .checks
            .iter()
            .take(6)
            .map(|c| match (c.actual, c.outcome) {
                (Some(v), GateOutcome::Pass) => format!(
                    "{}={} ({}{} ok)",
                    c.name,
                    format_plain_num(v),
                    c.op,
                    format_plain_num(c.threshold)
                ),
                (Some(v), GateOutcome::Fail) => format!(
                    "{}={} ({}{} FAIL)",
                    c.name,
                    format_plain_num(v),
                    c.op,
                    format_plain_num(c.threshold)
                ),
                (_, GateOutcome::Missing) | (None, _) => format!("{}=missing", c.name),
            })
            .collect::<Vec<_>>()
            .join(", ");
        format!(
            "gates (advisory): {} ({}/{} passed) — {}",
            self.status, self.passed, total, details
        )
    }

    pub fn to_json(&self) -> Value {
        json!({
            "advisory": true,
            "source_path": self.source_path,
            "status": self.status,
            "passed": self.passed,
            "failed": self.failed,
            "missing": self.missing,
            "checks": self.checks.iter().map(|c| json!({
                "name": c.name,
                "metric": c.metric,
                "op": c.op,
                "threshold": c.threshold,
                "actual": c.actual,
                "outcome": c.outcome.as_str(),
            })).collect::<Vec<_>>(),
        })
    }
}

fn load_gate_file(dir: &Path) -> Option<(String, Vec<GateRule>)> {
    let path = dir.join(".loop").join("gates.toml");
    let raw = fs::read_to_string(&path).ok()?;
    let parsed: GatesFile = toml::from_str(&raw).ok()?;
    (!parsed.gate.is_empty()).then(|| (path.to_string_lossy().into_owned(), parsed.gate))
}

fn eval_op(actual: f64, op: &str, threshold: f64) -> Option<bool> {
    match op.trim() {
        ">" => Some(actual > threshold),
        ">=" => Some(actual >= threshold),
        "<" => Some(actual < threshold),
        "<=" => Some(actual <= threshold),
        "==" | "=" => Some((actual - threshold).abs() <= 1e-12),
        _ => None,
    }
}

/// Best-effort evaluation of repo-local `.loop/gates.toml` against an
/// experiment's recorded metrics. Never errors and never blocks runs.
pub fn evaluate_gates(row: &model::ExperimentRow) -> Option<GateReport> {
    let metrics_raw = row
        .metrics_json
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())?;
    let (source_path, all_rules) = load_gate_file(Path::new(&row.workspace)).or_else(|| {
        if row.cwd != row.workspace {
            load_gate_file(Path::new(&row.cwd))
        } else {
            None
        }
    })?;
    let applicable: Vec<GateRule> = all_rules
        .into_iter()
        .filter(|rule| match (&rule.tag, &row.strategy_tag) {
            (None, _) => true,
            (Some(want), Some(have)) => want.trim().eq_ignore_ascii_case(have.trim()),
            (Some(_), None) => false,
        })
        .collect();
    if applicable.is_empty() {
        return None;
    }
    let mut checks = Vec::with_capacity(applicable.len());
    let mut passed = 0usize;
    let mut failed = 0usize;
    let mut missing = 0usize;
    for rule in applicable {
        let actual = extract_metric(Some(metrics_raw), &rule.metric);
        let outcome = match actual.and_then(|v| eval_op(v, &rule.op, rule.value)) {
            Some(true) => {
                passed += 1;
                GateOutcome::Pass
            }
            Some(false) => {
                failed += 1;
                GateOutcome::Fail
            }
            None => {
                missing += 1;
                GateOutcome::Missing
            }
        };
        checks.push(GateCheckResult {
            name: rule.name,
            metric: rule.metric,
            op: rule.op,
            threshold: rule.value,
            actual,
            outcome,
        });
    }
    let status = if failed > 0 {
        "FAIL"
    } else if missing > 0 {
        "PARTIAL"
    } else {
        "PASS"
    };
    Some(GateReport {
        source_path,
        status,
        passed,
        failed,
        missing,
        checks,
    })
}

/// Compact single-line `vs champion` delta for `[Managed Jobs Summary]` and
/// `loop-job exp show`.
pub fn champion_delta_line(
    current: &model::ExperimentRow,
    champion: &model::ExperimentRow,
) -> Option<String> {
    let entries = champion_delta_entries(current, champion);
    if entries.is_empty() {
        return None;
    }
    let short_champ = champion.exp_ref.chars().take(12).collect::<String>();
    let items = entries
        .into_iter()
        .take(6)
        .map(|(key, curr, base, delta)| {
            format!(
                "{} {} ({} vs {})",
                key,
                format_signed_delta(&key, delta),
                format_metric_value(&key, curr),
                format_metric_value(&key, base)
            )
        })
        .collect::<Vec<_>>()
        .join(", ");
    Some(format!(
        "vs champion ({} {}): {}",
        short_champ, champion.name, items
    ))
}

pub fn champion_delta_json(
    current: &model::ExperimentRow,
    champion: &model::ExperimentRow,
) -> Option<Value> {
    let entries = champion_delta_entries(current, champion);
    if entries.is_empty() {
        return None;
    }
    Some(json!({
        "champion_exp_ref": champion.exp_ref,
        "champion_name": champion.name,
        "champion_git_sha": champion.git_sha,
        "deltas": entries
            .into_iter()
            .map(|(metric, current_val, champion_val, delta)| {
                json!({
                    "metric": metric,
                    "current": current_val,
                    "champion": champion_val,
                    "delta": delta,
                })
            })
            .collect::<Vec<_>>(),
    }))
}

fn champion_delta_entries(
    current: &model::ExperimentRow,
    champion: &model::ExperimentRow,
) -> Vec<(String, f64, f64, f64)> {
    let curr_map = current
        .metrics_json
        .as_deref()
        .and_then(|s| serde_json::from_str::<Value>(s).ok())
        .map(|v| flatten_numeric_metrics(&v))
        .unwrap_or_default();
    let champ_map = champion
        .metrics_json
        .as_deref()
        .and_then(|s| serde_json::from_str::<Value>(s).ok())
        .map(|v| flatten_numeric_metrics(&v))
        .unwrap_or_default();
    if curr_map.is_empty() || champ_map.is_empty() {
        return Vec::new();
    }
    let preferred = [
        "net_bp",
        "1.2ms.net_bp",
        "2.5ms.net_bp",
        "net_usd",
        "boot_p05",
        "1.2ms.boot_p05",
        "2.5ms.boot_p05",
        "boot_p5",
        "inflight_pct",
        "2.5ms.inflight_pct",
        "fills",
        "max_dd",
        "sharpe",
    ];
    let mut ordered = Vec::new();
    for pref in preferred {
        if let Some((key, &cv)) = curr_map.iter().find(|(k, _)| {
            k.eq_ignore_ascii_case(pref) || k.to_ascii_lowercase().ends_with(&format!(".{pref}"))
        }) && let Some(&bv) = champ_map.get(key)
            && !ordered
                .iter()
                .any(|(existing, _, _, _): &(String, f64, f64, f64)| existing == key)
        {
            ordered.push((key.clone(), cv, bv, cv - bv));
        }
    }
    for (key, &cv) in &curr_map {
        if let Some(&bv) = champ_map.get(key)
            && !ordered.iter().any(|(existing, _, _, _)| existing == key)
        {
            ordered.push((key.clone(), cv, bv, cv - bv));
        }
    }
    ordered
}

fn format_plain_num(v: f64) -> String {
    if v.fract().abs() < 1e-9 && v.abs() < 1e12 {
        format!("{}", v.round() as i64)
    } else {
        format!("{v:.2}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_row(exp_ref: &str, params: &str, metrics: &str) -> model::ExperimentRow {
        model::ExperimentRow {
            exp_ref: exp_ref.into(),
            job_ref: format!("job_{exp_ref}"),
            task_ref: "tsk_1".into(),
            workspace: "/work/dev/orion-hft".into(),
            project: "orion-hft".into(),
            name: "leadmm-scan".into(),
            strategy_tag: Some("leadmm".into()),
            hypothesis: Some("test toxshield".into()),
            command: "hft-replay".into(),
            cwd: "/work/dev/orion-hft".into(),
            git_sha: Some("43e8d87abcde".into()),
            git_branch: Some("main".into()),
            git_dirty: Some(false),
            state: "COMPLETED".into(),
            exit_code: Some(0),
            duration_seconds: Some(120),
            params_json: Some(params.into()),
            metrics_json: Some(metrics.into()),
            artifacts_json: None,
            verdict: "EXPLORE".into(),
            verdict_note: None,
            created_at: model::now(),
            updated_at: model::now(),
            completed_at: Some(model::now()),
        }
    }

    #[test]
    fn extracts_flat_and_nested_metrics() {
        let json = r#"{"net_bp": 0.42, "lat_2_5ms": {"boot_p05": -0.02, "inflight_pct": 8.1}}"#;
        assert_eq!(extract_metric(Some(json), "net_bp"), Some(0.42));
        assert_eq!(
            extract_metric(Some(json), "lat_2_5ms.boot_p05"),
            Some(-0.02)
        );
        assert_eq!(extract_metric(Some(json), "inflight_pct"), Some(8.1));
        assert_eq!(extract_metric(Some(json), "missing"), None);
    }

    #[test]
    fn compare_computes_param_diffs_and_metric_deltas() {
        let a = sample_row(
            "exp_a",
            r#"{"max_inv": 1, "halt": false}"#,
            r#"{"net_bp": 0.30, "fills": 100}"#,
        );
        let b = sample_row(
            "exp_b",
            r#"{"max_inv": 2, "halt": false}"#,
            r#"{"net_bp": 0.55, "fills": 120}"#,
        );
        let cmp = compare_json(&a, &b);
        assert_eq!(cmp["git_same"], Value::Bool(true));
        assert!(cmp["params_diff"].get("max_inv").is_some());
        assert!(cmp["params_diff"].get("halt").is_none());
        let deltas = cmp["metrics_delta"].as_array().unwrap();
        let net_bp = deltas.iter().find(|d| d["metric"] == "net_bp").unwrap();
        assert!((net_bp["delta"].as_f64().unwrap() - 0.25).abs() < 1e-9);
    }

    #[test]
    fn evaluates_repo_local_advisory_gates_from_toml() {
        let dir = tempfile::tempdir().unwrap();
        let loop_dir = dir.path().join(".loop");
        fs::create_dir_all(&loop_dir).unwrap();
        fs::write(
            loop_dir.join("gates.toml"),
            r#"
[[gate]]
name = "1.2ms_boot_p05"
metric = "1.2ms.boot_p05"
op = ">"
value = 0.0

[[gate]]
name = "2.5ms_boot_p05"
metric = "2.5ms.boot_p05"
op = ">"
value = 0.0

[[gate]]
name = "2.5ms_inflight"
metric = "2.5ms.inflight_pct"
op = "<"
value = 10.0

[[gate]]
name = "other_strategy_only"
metric = "sharpe"
op = ">"
value = 2.0
tag = "regime-x"
"#,
        )
        .unwrap();

        let mut row = sample_row(
            "exp_skhy",
            r#"{"halt": true}"#,
            r#"{"1.2ms":{"net_bp":4.45,"boot_p05":0.02},"2.5ms":{"net_bp":3.39,"boot_p05":-0.02,"inflight_pct":8.1},"fills":37}"#,
        );
        row.workspace = dir.path().to_string_lossy().into_owned();
        row.cwd = row.workspace.clone();

        let report = evaluate_gates(&row).expect("gate report");
        assert_eq!(report.status, "FAIL");
        assert_eq!(report.passed, 2);
        assert_eq!(report.failed, 1);
        assert_eq!(report.missing, 0);
        let line = report.summary_line();
        assert!(line.contains("gates (advisory): FAIL (2/3 passed)"));
        assert!(line.contains("2.5ms_boot_p05=-0.02 (>0 FAIL)"));
    }

    #[test]
    fn champion_delta_line_highlights_shared_metrics() {
        let champ = sample_row(
            "exp_champ123456",
            "{}",
            r#"{"net_bp": 3.60, "boot_p05": 0.01, "fills": 40}"#,
        );
        let curr = sample_row(
            "exp_curr123456",
            "{}",
            r#"{"net_bp": 4.45, "boot_p05": 0.03, "fills": 37}"#,
        );
        let line = champion_delta_line(&curr, &champ).expect("delta line");
        assert!(line.contains("vs champion (exp_champ123"));
        assert!(line.contains("net_bp +0.85 bp"));
        assert!(line.contains("fills -3"));
    }

    #[test]
    fn experiment_classifier_filters_build_and_shell_noise() {
        assert!(!is_experiment_command(
            "cargo",
            "cargo build --release -p hft-replay",
            None
        ));
        assert!(!is_experiment_command(
            "cargo",
            "cargo test --lib leadmm",
            None
        ));
        assert!(!is_experiment_command(
            "rustc",
            "/usr/bin/rustc --crate-name hft_replay",
            None
        ));
        assert!(!is_experiment_command("jq", "jq . metrics.json", None));
        assert!(!is_experiment_command("pi", "pi --model gemini", None));
        assert!(is_experiment_command(
            "hft-replay",
            "hft-replay --leadmm --symbol MU",
            None
        ));
        assert!(is_experiment_command(
            "custom",
            "python3 scripts/run.py",
            Some(r#"{"kind":"experiment"}"#)
        ));
        assert_eq!(
            infer_strategy_tag("cargo", "cargo build -p leadmm", "/work/dev/orion-hft"),
            None
        );
        assert_eq!(
            infer_strategy_tag("hft-replay", "hft-replay --leadmm", "/work/dev/orion-hft")
                .as_deref(),
            Some("leadmm")
        );
    }
}
