//! Usage metering and live quota snapshot for JEV (TypeSafe AI) and OpenCode Go.
//!
//! - OpenCode Go exposes a live quota endpoint (`GET https://opencode.ai/zen/go/v1/usage`)
//!   returning `rolling`, `weekly`, and `monthly` utilization percentages and reset timestamps.
//! - TypeSafe AI JEV does not expose a `/v1/usage` endpoint, so we meter every call's
//!   `input_tokens` and `output_tokens` into `~/.local/share/loop/supervisor-usage.json`
//!   (`0600`) grouped by `YYYY-MM` and compare against the user's configured monthly budget.

use super::SupervisorConfig;
use super::http_client::get_json;
use super::opencode_go::DEFAULT_USER_AGENT;
use crate::engine::model;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;

pub const OPENCODE_USAGE_URL: &str = "https://opencode.ai/zen/go/v1/usage";
pub const TYPESAFE_MODELS_URL: &str = "https://api.typesafe.ai/v1/models";
pub const DEFAULT_JEV_MONTHLY_BUDGET: u64 = 10_000_000;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct JevMonthMeter {
    pub calls: u64,
    pub input_tokens: u64,
    pub output_tokens: u64,
    #[serde(default)]
    pub last_model: Option<String>,
    #[serde(default)]
    pub last_call_at: Option<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct OpenCodeMonthMeter {
    pub calls: u64,
    pub prompt_tokens: u64,
    pub completion_tokens: u64,
    pub cached_tokens: u64,
    pub list_cost_usd: f64,
    pub allowance_usd: f64,
    #[serde(default)]
    pub last_call_at: Option<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct UsageLedger {
    #[serde(default)]
    pub jev: BTreeMap<String, JevMonthMeter>,
    #[serde(default)]
    pub opencode_go: BTreeMap<String, OpenCodeMonthMeter>,
}

pub fn ledger_path() -> PathBuf {
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop/supervisor-usage.json"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-supervisor-usage.json"))
}

pub fn current_month_key() -> String {
    let now = model::now();
    now.chars().take(7).collect()
}

pub fn load_ledger() -> UsageLedger {
    let path = ledger_path();
    fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str(&raw).ok())
        .unwrap_or_default()
}

fn save_ledger(ledger: &UsageLedger) {
    let path = ledger_path();
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("json.tmp");
    let Ok(bytes) = serde_json::to_vec_pretty(ledger) else {
        return;
    };
    if let Ok(mut file) = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&tmp)
        && file.write_all(&bytes).is_ok()
    {
        let _ = fs::rename(&tmp, &path);
    }
}

pub fn record_jev(model_name: &str, usage: Option<&Value>) {
    let input_tokens = usage
        .and_then(|u| u.get("input_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let output_tokens = usage
        .and_then(|u| u.get("output_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let mut ledger = load_ledger();
    let entry = ledger.jev.entry(current_month_key()).or_default();
    entry.calls = entry.calls.saturating_add(1);
    entry.input_tokens = entry.input_tokens.saturating_add(input_tokens);
    entry.output_tokens = entry.output_tokens.saturating_add(output_tokens);
    entry.last_model = Some(model_name.to_owned());
    entry.last_call_at = Some(model::now());
    save_ledger(&ledger);
}

pub fn record_opencode(usage: &Value) {
    let prompt_tokens = usage
        .get("prompt_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let completion_tokens = usage
        .get("completion_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cached_tokens = usage
        .pointer("/prompt_tokens_details/cached_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let list_cost = usage
        .pointer("/opencode/list_cost")
        .and_then(Value::as_f64)
        .unwrap_or(0.0);
    let allowance = usage
        .pointer("/opencode/allowance")
        .and_then(Value::as_f64)
        .unwrap_or(0.0);

    let mut ledger = load_ledger();
    let entry = ledger.opencode_go.entry(current_month_key()).or_default();
    entry.calls = entry.calls.saturating_add(1);
    entry.prompt_tokens = entry.prompt_tokens.saturating_add(prompt_tokens);
    entry.completion_tokens = entry.completion_tokens.saturating_add(completion_tokens);
    entry.cached_tokens = entry.cached_tokens.saturating_add(cached_tokens);
    entry.list_cost_usd += list_cost;
    entry.allowance_usd += allowance;
    entry.last_call_at = Some(model::now());
    save_ledger(&ledger);
}

/// Fetch a unified usage snapshot combining live OpenCode Go quota windows and
/// local monthly metering for JEV.
pub fn fetch_usage_snapshot(config: &SupervisorConfig) -> Value {
    let month = current_month_key();
    let ledger = load_ledger();
    let jev_meter = ledger.jev.get(&month).cloned().unwrap_or_default();
    let oc_meter = ledger.opencode_go.get(&month).cloned().unwrap_or_default();

    let jev_budget = config.jev_monthly_budget.max(1);
    let jev_used_tokens = jev_meter
        .input_tokens
        .saturating_add(jev_meter.output_tokens);
    let jev_used_pct = ((jev_used_tokens as f64 / jev_budget as f64) * 100.0).clamp(0.0, 100.0);
    let jev_remaining_pct = (100.0 - jev_used_pct).clamp(0.0, 100.0);

    let jev_configured = config.typesafe_api_key.is_some();
    let jev_online = config.typesafe_api_key.as_deref().map(|key| {
        let auth = format!("Bearer {key}");
        get_json(TYPESAFE_MODELS_URL, &[("Authorization", &auth)], 8)
            .map(|r| (200..300).contains(&r.status))
            .unwrap_or(false)
    });

    let opencode_configured = config.opencode_go_api_key.is_some();
    let opencode_live = config.opencode_go_api_key.as_deref().and_then(|key| {
        let auth = format!("Bearer {key}");
        let resp = get_json(
            OPENCODE_USAGE_URL,
            &[
                ("Authorization", auth.as_str()),
                ("User-Agent", DEFAULT_USER_AGENT),
            ],
            8,
        )
        .ok()?;
        if !(200..300).contains(&resp.status) {
            return None;
        }
        serde_json::from_str::<Value>(&resp.body).ok()
    });

    let oc_usage = opencode_live
        .as_ref()
        .and_then(|v| v.get("usage"))
        .cloned()
        .unwrap_or(Value::Null);
    let oc_monthly_used = oc_usage.pointer("/monthly/percent").and_then(Value::as_f64);
    let oc_monthly_remaining = oc_monthly_used.map(|p| (100.0 - p).clamp(0.0, 100.0));

    json!({
        "observed_at": model::now(),
        "month": month,
        "jev": {
            "configured": jev_configured,
            "online": jev_online,
            "model": config.jev_model,
            "calls": jev_meter.calls,
            "input_tokens": jev_meter.input_tokens,
            "output_tokens": jev_meter.output_tokens,
            "total_tokens": jev_used_tokens,
            "monthly_budget_tokens": jev_budget,
            "used_percent": (jev_used_pct * 100.0).round() / 100.0,
            "remaining_percent": (jev_remaining_pct * 100.0).round() / 100.0,
            "last_call_at": jev_meter.last_call_at,
            "source": "local_ledger",
        },
        "opencode_go": {
            "configured": opencode_configured,
            "online": opencode_live.is_some(),
            "model": config.opencode_model,
            "live": oc_usage,
            "monthly_used_percent": oc_monthly_used,
            "monthly_remaining_percent": oc_monthly_remaining,
            "local_calls": oc_meter.calls,
            "local_prompt_tokens": oc_meter.prompt_tokens,
            "local_completion_tokens": oc_meter.completion_tokens,
            "local_cached_tokens": oc_meter.cached_tokens,
            "local_list_cost_usd": oc_meter.list_cost_usd,
            "local_allowance_usd": oc_meter.allowance_usd,
            "last_call_at": oc_meter.last_call_at,
            "source": if opencode_live.is_some() { "live_api" } else { "local_ledger" },
        }
    })
}
