//! System 1 (JEV) task routing and dynamic escalation policy.
//!
//! Aligns Loop's execution routing with Pi CLI (DeepSeek V4.1 Flash ONLY) and
//! AGY CLI (all Gemini 4 models: Helium / Neon / Carbon / Orchestrator):
//! - **L0 (Batch / Housekeeping)**: `pi` CLI · `opencode-go/deepseek-v4.1-flash`
//!   (falls back to `agy` · `gemini-4-helium-medium` when OpenCode 5h quota < 15%)
//! - **L1 (Fast Everyday Coding)**: `agy` CLI · `gemini-4-helium` (`medium` / `high`)
//! - **L2-Eng (Engineering / BugFix / DataOps / General)**: `pi` CLI · `opencode-go/deepseek-v4.1-flash`
//!   (falls back to `agy` · `gemini-4-neon-high` when OpenCode 5h quota < 25%)
//! - **L2-Research (StrategyResearch)**: `agy` CLI · `gemini-4-neon-high` (`high`)
//! - **L3 (Deepest Bugs / Architecture / Strategy Research)**: `agy` CLI · `gemini-4-carbon-high` (`high`)
//!   or `gemini-pro-orchestrator` (Carbon planner + Helium executor)

use super::jev::{JevAnswer, JevClient, JevQuestion, JevResponse, NoulCriteria};
use crate::engine::{
    Result,
    routing_policy::{self, RouteTarget, RoutingPolicy},
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::BTreeMap;

/// OpenCode Go 5h rolling remaining percentage below which L0 tasks shift to AGY Helium.
pub const OPENCODE_ROLLING_MIN_REMAINING_PCT: f64 = 15.0;

/// OpenCode Go 5h rolling remaining percentage below which L2 engineering tasks fall back to AGY Neon.
pub const OPENCODE_L2_MIN_REMAINING_PCT: f64 = 25.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkloadKind {
    DataOps,
    BugFix,
    Engineering,
    StrategyResearch,
    General,
}

impl WorkloadKind {
    pub fn from_choice(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "data_ops" => Self::DataOps,
            "bug_fix" => Self::BugFix,
            "engineering" => Self::Engineering,
            "strategy_research" => Self::StrategyResearch,
            _ => Self::General,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum RoutingTier {
    L0,
    L1,
    L2,
    L3,
}

impl RoutingTier {
    pub fn from_choice(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "l0_batch" | "l0" => Self::L0,
            "l1_fast" | "l1" => Self::L1,
            "l2_standard" | "l2" => Self::L2,
            "l3_deep" | "l3" => Self::L3,
            _ => Self::L2,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct RouteRequest {
    pub prompt: String,
    #[serde(default)]
    pub workspace: Option<String>,
    #[serde(default)]
    pub project: Option<String>,
    #[serde(default)]
    pub host: Option<String>,
    /// Optional OpenCode Go 5h rolling remaining percentage (0..100).
    #[serde(default)]
    pub opencode_rolling_remaining_pct: Option<f64>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RouteDecision {
    pub tier: RoutingTier,
    pub workload: WorkloadKind,
    pub provider: String,
    pub model: Option<String>,
    pub effort: Option<String>,
    /// Wire model string ready for `loop_submit_task` (`opencode-go/deepseek-v4.1-flash`, `gemini-4-carbon-high`, `gemini-pro-orchestrator`, etc.).
    pub wire_model: Option<String>,
    pub use_orchestrator: bool,
    pub confidence: f64,
    pub quota_adjusted: bool,
    pub source: String,
    pub reason: String,
    pub elapsed_ms: u64,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct EscalationRequest {
    pub current_provider: String,
    #[serde(default)]
    pub current_model: Option<String>,
    #[serde(default)]
    pub current_effort: Option<String>,
    #[serde(default)]
    pub failure_count: u32,
    #[serde(default)]
    pub error_summary: Option<String>,
    #[serde(default)]
    pub broad_implementation: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct EscalationDecision {
    pub escalate: bool,
    pub needs_human: bool,
    pub next_provider: String,
    pub next_model: Option<String>,
    pub next_effort: Option<String>,
    pub next_wire_model: Option<String>,
    pub reason: String,
}

/// Evaluate task routing via System 1 (TypeSafe AI JEV) in ~200–350ms.
pub fn route_with_jev(client: &JevClient, req: &RouteRequest) -> Result<RouteDecision> {
    let mut questions = BTreeMap::new();

    let mut workload_criteria = BTreeMap::new();
    workload_criteria.insert(
        "data_ops".to_owned(),
        json!("Data cleaning, ETL, CSV/Parquet conversion, log scanning, file/git housekeeping, directory cleanup, or simple scripts."),
    );
    workload_criteria.insert(
        "bug_fix".to_owned(),
        json!("Diagnosing and fixing software bugs, test failures, race conditions, crashes, or regressions."),
    );
    workload_criteria.insert(
        "engineering".to_owned(),
        json!("Feature development, refactoring, API/UI/engine implementation, system architecture design, or unit testing."),
    );
    workload_criteria.insert(
        "strategy_research".to_owned(),
        json!("Quantitative trading strategy research, backtest hypothesis design, factor/signal attribution, alpha decay or microstructure analysis."),
    );
    workload_criteria.insert(
        "general".to_owned(),
        json!("General host inspection, ops checks, summaries, or miscellaneous requests."),
    );
    questions.insert(
        "workload".to_owned(),
        JevQuestion::Choice {
            instructions: json!(
                "Classify the primary workload type of this engineering/research task."
            ),
            criteria: workload_criteria,
        },
    );

    let mut tier_criteria = BTreeMap::new();
    tier_criteria.insert(
        "l0_batch".to_owned(),
        json!("L0 batch/housekeeping: data cleanup, CSV/Parquet scripts, log scanning, git worktree cleanup, boilerplate, or trivial single-line bug with obvious stack trace."),
    );
    tier_criteria.insert(
        "l1_fast".to_owned(),
        json!("L1 fast everyday coding: well-specified small feature, adding unit tests, config/doc/dependency updates, or straightforward edit needing no upfront architecture planning."),
    );
    tier_criteria.insert(
        "l2_standard".to_owned(),
        json!("L2 primary engineering: multi-file feature implementation, module refactoring, cross-file bug fix, or standard backtest/data pipeline development."),
    );
    tier_criteria.insert(
        "l3_deep".to_owned(),
        json!("L3 hardest frontier reasoning: root-cause-unknown concurrency/memory/state-machine bug, core system architecture design from scratch, security audit, or deep quantitative strategy/factor research."),
    );
    questions.insert(
        "complexity_tier".to_owned(),
        JevQuestion::Choice {
            instructions: json!(
                "Assign the complexity tier (L0..L3) to pick the optimal model tier."
            ),
            criteria: tier_criteria,
        },
    );

    questions.insert(
        "use_orchestrator".to_owned(),
        JevQuestion::Noul {
            instructions: json!("Does this task combine multi-step planning with broad multi-file code edits and test loops where pairing a Carbon Planner with a fast Executor (Helium) is better than a single monolithic reasoning model?"),
            criteria: Some(NoulCriteria {
                when_true: json!("Multi-file feature build, module refactor, or architecture redesign that also requires implementing files and running build/test loops."),
                when_false: json!("Pure root-cause diagnosis, subtle race condition debugging, mathematical/quantitative strategy research, or short single-file edits."),
            }),
        },
    );

    let state = json!({
        "prompt": truncate_chars(&req.prompt, 2000),
        "workspace": req.workspace,
        "project": req.project,
        "host": req.host,
    });

    let resp = client.evaluate(state, questions)?;
    Ok(resolve_from_jev_response(&resp, req))
}

/// Deterministic Rust mapping from JEV probabilities + quota state to an exact CLI/model/effort tuple.
pub fn resolve_from_jev_response(resp: &JevResponse, req: &RouteRequest) -> RouteDecision {
    let policy = routing_policy::load_default();
    resolve_from_jev_response_with_policy(resp, req, &policy)
}

pub fn resolve_from_jev_response_with_policy(
    resp: &JevResponse,
    req: &RouteRequest,
    policy: &RoutingPolicy,
) -> RouteDecision {
    let workload = match resp.answers.get("workload") {
        Some(JevAnswer::Choice { choice, .. }) => WorkloadKind::from_choice(choice),
        _ => WorkloadKind::General,
    };
    let (mut tier, confidence) = match resp.answers.get("complexity_tier") {
        Some(JevAnswer::Choice {
            choice, confidence, ..
        }) => (RoutingTier::from_choice(choice), *confidence),
        _ => (RoutingTier::L2, 0.5),
    };
    let orch_prob = match resp.answers.get("use_orchestrator") {
        Some(JevAnswer::Noul { noul }) => *noul,
        _ => 0.0,
    };

    // Guardrail: deep strategy research or low-confidence L0/L1 bug fixes bump up one notch.
    if workload == WorkloadKind::StrategyResearch && tier < RoutingTier::L2 {
        tier = RoutingTier::L2;
    }
    let use_orchestrator = matches!(tier, RoutingTier::L3) && orch_prob >= 0.65;

    let mut decision = materialize_tier_with_policy(
        tier,
        workload,
        use_orchestrator,
        confidence,
        req.opencode_rolling_remaining_pct,
        "jev",
        resp.elapsed_ms,
        policy,
    );
    decision.reason = format!(
        "{} (jev={}, conf={confidence:.2}, orch={orch_prob:.2}, {}ms)",
        decision.reason, resp.model, resp.elapsed_ms
    );
    decision
}

/// Deterministic offline fallback when JEV API key is absent or unreachable.
pub fn route_heuristic(req: &RouteRequest) -> RouteDecision {
    let policy = routing_policy::load_default();
    route_heuristic_with_policy(req, &policy)
}

pub fn route_heuristic_with_policy(req: &RouteRequest, policy: &RoutingPolicy) -> RouteDecision {
    let lower = req.prompt.to_ascii_lowercase();

    let is_strategy = contains_any(
        &lower,
        &[
            "策略",
            "因子",
            "回测",
            "alpha",
            "sharpe",
            "滑点",
            "微结构",
            "盘口",
            "归因",
            "leadmm",
            "backtest",
            "signal",
            "strategy",
        ],
    );
    let is_l3_deep = contains_any(
        &lower,
        &[
            "架构设计",
            "底层架构",
            "从零设计",
            "死锁",
            "竞态",
            "内存泄漏",
            "根因",
            "疑难",
            "并发",
            "状态机",
            "安全审计",
            "race condition",
            "deadlock",
            "architecture",
            "root cause",
            "memory leak",
        ],
    );
    let is_bug = contains_any(
        &lower,
        &[
            "bug",
            "报错",
            "修复",
            "崩溃",
            "crash",
            "panic",
            "失败",
            "error",
            "异常",
            "修一下",
        ],
    );
    let is_data_ops = contains_any(
        &lower,
        &[
            "数据整理",
            "清洗",
            "csv",
            "parquet",
            "日志",
            "统计",
            "清理",
            "worktree",
            "同步",
            "磁盘",
            "目录",
            "git status",
            "cleanup",
            "etl",
        ],
    );
    let is_l1_fast = contains_any(
        &lower,
        &[
            "单测",
            "unit test",
            "文档",
            "readme",
            "配置",
            "升级依赖",
            "typo",
            "格式化",
            "文案",
            "微调",
            "小改",
        ],
    );
    let broad_impl = contains_any(
        &lower,
        &[
            "重构",
            "多文件",
            "跨模块",
            "完整实现",
            "端到端",
            "refactor",
            "implement",
            "迁移",
        ],
    );

    let workload = if is_strategy {
        WorkloadKind::StrategyResearch
    } else if is_bug {
        WorkloadKind::BugFix
    } else if is_data_ops {
        WorkloadKind::DataOps
    } else if broad_impl || is_l3_deep || is_l1_fast {
        WorkloadKind::Engineering
    } else {
        WorkloadKind::General
    };

    let tier = if is_l3_deep || (is_strategy && !is_data_ops) {
        RoutingTier::L3
    } else if is_data_ops && !broad_impl {
        RoutingTier::L0
    } else if is_l1_fast && !broad_impl && !is_bug {
        RoutingTier::L1
    } else if is_bug || broad_impl {
        RoutingTier::L2
    } else if req.prompt.chars().count() <= 60 {
        RoutingTier::L1
    } else {
        RoutingTier::L2
    };

    let use_orchestrator = matches!(tier, RoutingTier::L3) && broad_impl && !is_strategy;
    materialize_tier_with_policy(
        tier,
        workload,
        use_orchestrator,
        0.65,
        req.opencode_rolling_remaining_pct,
        "heuristic_fallback",
        0,
        policy,
    )
}

fn target_tuple(
    target: &RouteTarget,
    label: &str,
) -> (
    String,
    Option<String>,
    Option<String>,
    Option<String>,
    String,
) {
    let wire = target.resolved_wire_model();
    let eff_desc = target.effort.as_deref().unwrap_or("default");
    let reason = format!(
        "{label} routed to {} {} ({eff_desc})",
        target.provider, wire
    );
    (
        target.provider.clone(),
        Some(target.model.clone()),
        target.effort.clone(),
        Some(wire),
        reason,
    )
}

#[allow(clippy::too_many_arguments)]
fn materialize_tier_with_policy(
    tier: RoutingTier,
    workload: WorkloadKind,
    use_orchestrator: bool,
    confidence: f64,
    opencode_rolling_remaining_pct: Option<f64>,
    source: &str,
    elapsed_ms: u64,
    policy: &RoutingPolicy,
) -> RouteDecision {
    let mut quota_adjusted = false;
    let l0_min = policy.quota_thresholds.opencode_5h_l0_min_pct;
    let l2_min = policy.quota_thresholds.opencode_5h_l2_min_pct;

    let (provider, model, effort, wire_model, reason) = match tier {
        RoutingTier::L0 => {
            if opencode_rolling_remaining_pct.is_some_and(|rem| !rem.is_finite() || rem < l0_min) {
                quota_adjusted = true;
                target_tuple(
                    &policy.tiers.l0_fallback,
                    "L0 shifted due to low OpenCode Go 5h quota and",
                )
            } else {
                target_tuple(&policy.tiers.l0_primary, "L0 batch/housekeeping")
            }
        }
        RoutingTier::L1 => {
            if workload == WorkloadKind::BugFix {
                target_tuple(&policy.tiers.l1_bugfix, "L1 bugfix execution")
            } else {
                target_tuple(&policy.tiers.l1_default, "L1 fast execution")
            }
        }
        RoutingTier::L2 => {
            if workload == WorkloadKind::StrategyResearch {
                target_tuple(&policy.tiers.l2_research, "L2 strategy research")
            } else if opencode_rolling_remaining_pct
                .is_some_and(|rem| !rem.is_finite() || rem < l2_min)
            {
                quota_adjusted = true;
                target_tuple(
                    &policy.tiers.l2_eng_fallback,
                    "L2 engineering shifted due to low OpenCode Go 5h quota and",
                )
            } else {
                target_tuple(&policy.tiers.l2_eng_primary, "L2 engineering/bugfix")
            }
        }
        RoutingTier::L3 => {
            if use_orchestrator {
                target_tuple(
                    &policy.tiers.l3_orchestrator,
                    "L3 deep architecture + broad implementation",
                )
            } else {
                target_tuple(
                    &policy.tiers.l3_primary,
                    "L3 deepest reasoning/bug/research",
                )
            }
        }
    };

    RouteDecision {
        tier,
        workload,
        provider,
        model,
        effort,
        wire_model,
        use_orchestrator,
        confidence,
        quota_adjusted,
        source: source.to_owned(),
        reason,
        elapsed_ms,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum EscalationBand {
    Lower,
    L2High,
    L3Ceiling,
    Unknown,
}

fn canonical_base_model(provider: &str, raw_model: &str) -> String {
    let prov = provider.trim().to_ascii_lowercase();
    let (base_opt, _) = crate::engine::model::split_model_effort(Some(raw_model));
    let Some(base_raw) = base_opt else {
        return String::new();
    };
    let lower = base_raw.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return String::new();
    }
    if prov == "pi" {
        routing_policy::strip_pi_provider_prefix(&lower).to_owned()
    } else if prov == "agy" {
        routing_policy::strip_agy_effort_suffix(&lower).to_owned()
    } else {
        lower
    }
}

fn classify_known_escalation_band(provider: &str, canonical_base: &str) -> EscalationBand {
    match (provider, canonical_base) {
        (
            "pi",
            "deepseek-v4.1-flash" | "deepseek-v4-pro" | "gemini-4-helium" | "gemini-4-hydrogen",
        )
        | ("agy", "gemini-4-helium" | "gemini-4-hydrogen" | "claude-sonnet-5-5")
        | ("claude", "claude-sonnet-5-5") => EscalationBand::Lower,
        ("pi", "gemini-4-neon") | ("agy", "gemini-4-neon" | "gemini-pro-orchestrator-neon") => {
            EscalationBand::L2High
        }
        ("pi", "gemini-4-carbon")
        | (
            "agy",
            "gemini-4-carbon"
            | "gemini-pro-orchestrator"
            | "gemini-pro-orchestrator-argon"
            | "claude-opus-5-5",
        )
        | ("claude", "claude-opus-5-5") => EscalationBand::L3Ceiling,
        _ => EscalationBand::Unknown,
    }
}

/// Deterministic escalation ladder driven by hot-reloadable `RoutingPolicy`.
pub fn compute_escalation(req: &EscalationRequest) -> EscalationDecision {
    let policy = routing_policy::load_default();
    compute_escalation_with_policy(req, &policy)
}

pub fn compute_escalation_with_policy(
    req: &EscalationRequest,
    policy: &RoutingPolicy,
) -> EscalationDecision {
    let provider = req.current_provider.trim().to_ascii_lowercase();
    let (explicit_base, explicit_embedded_effort) =
        crate::engine::model::split_model_effort(req.current_model.as_deref());
    let fallback_default = policy
        .default_model_for(&provider)
        .or_else(|| (provider == "pi").then_some(crate::engine::model::PI_DEFAULT_MODEL));
    let (fallback_base, fallback_embedded_effort) =
        crate::engine::model::split_model_effort(fallback_default);

    let effective_model_opt = explicit_base
        .or(fallback_base)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let effective_effort = req
        .current_effort
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.to_ascii_lowercase())
        .or_else(|| {
            explicit_embedded_effort
                .or(fallback_embedded_effort)
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty())
        });

    let ceiling = &policy.tiers.l3_primary;
    let stay_decision = |needs_human: bool, reason: String| -> EscalationDecision {
        if !provider.is_empty()
            && let Some(eff_model) = effective_model_opt
        {
            let wire = RouteTarget {
                provider: provider.clone(),
                model: eff_model.to_owned(),
                effort: effective_effort.clone(),
                wire_model: None,
            }
            .resolved_wire_model();
            EscalationDecision {
                escalate: false,
                needs_human,
                next_provider: provider.clone(),
                next_model: Some(eff_model.to_owned()),
                next_effort: effective_effort.clone(),
                next_wire_model: Some(wire),
                reason,
            }
        } else {
            EscalationDecision {
                escalate: false,
                needs_human,
                next_provider: ceiling.provider.clone(),
                next_model: Some(ceiling.model.clone()),
                next_effort: ceiling.effort.clone(),
                next_wire_model: Some(ceiling.resolved_wire_model()),
                reason,
            }
        }
    };

    if req.failure_count < 1 {
        return stay_decision(
            false,
            "no failures recorded; stay on current tier".to_owned(),
        );
    }

    let model = effective_model_opt.unwrap_or("").to_ascii_lowercase();
    let canonical_base = canonical_base_model(&provider, &model);

    let l2_mid = &policy.tiers.l2_eng_fallback;
    let top = if req.broad_implementation {
        &policy.tiers.l3_orchestrator
    } else {
        &policy.tiers.l3_primary
    };

    let is_same_hop = |target: &RouteTarget| -> bool {
        let target_prov = target.provider.trim().to_ascii_lowercase();
        if target_prov != provider {
            return false;
        }
        if !model.is_empty() && policy.target_matches(target, &provider, &model) {
            return true;
        }
        let target_base = canonical_base_model(&target_prov, &target.model);
        !canonical_base.is_empty() && target_base == canonical_base
    };

    // Top-down exact tier identity resolution prevents substring collisions (e.g. L2 fallback
    // containing "deepseek"/"helium" or L3 containing "neon") from self-looping.
    let at_l3 = !model.is_empty()
        && (policy.target_matches(&policy.tiers.l3_primary, &provider, &model)
            || policy.target_matches(&policy.tiers.l3_orchestrator, &provider, &model));
    if at_l3 {
        return stay_decision(
            true,
            "already at top-tier L3 model; needs human inspection".to_owned(),
        );
    }

    let at_l2_high = !model.is_empty()
        && (policy.target_matches(l2_mid, &provider, &model)
            || policy.target_matches(&policy.tiers.l2_research, &provider, &model));
    let at_lower = !model.is_empty()
        && (policy.target_matches(&policy.tiers.l0_primary, &provider, &model)
            || policy.target_matches(&policy.tiers.l0_fallback, &provider, &model)
            || policy.target_matches(&policy.tiers.l1_default, &provider, &model)
            || policy.target_matches(&policy.tiers.l1_bugfix, &provider, &model)
            || policy.target_matches(&policy.tiers.l2_eng_primary, &provider, &model));

    let mut at_known_l3_ceiling = false;
    let mut candidate = if at_l2_high {
        Some((top, true))
    } else if at_lower {
        Some((l2_mid, false))
    } else {
        match classify_known_escalation_band(&provider, &canonical_base) {
            EscalationBand::Lower => Some((l2_mid, false)),
            EscalationBand::L2High => Some((top, true)),
            EscalationBand::L3Ceiling => {
                at_known_l3_ceiling = true;
                None
            }
            EscalationBand::Unknown => None,
        }
    };

    if at_known_l3_ceiling {
        return stay_decision(
            true,
            "already at top-tier L3 model; needs human inspection".to_owned(),
        );
    }

    // Unconditional anti-cycle guard: never escalate to an identical `(provider, base_model)`.
    let mut blocked_same_hop = false;
    if let Some((target, false)) = candidate
        && is_same_hop(target)
    {
        candidate = Some((top, true));
    }
    if let Some((target, _)) = candidate
        && is_same_hop(target)
    {
        candidate = None;
        blocked_same_hop = true;
    }

    let display_model = if model.is_empty() { "default" } else { &model };
    if let Some((target, is_top)) = candidate {
        let next_wire = target.resolved_wire_model();
        let reason = if is_top {
            format!(
                "escalated after {} failure(s) to top-tier {} ({next_wire})",
                req.failure_count, target.provider
            )
        } else {
            format!(
                "escalated from {provider}/{display_model} after {} failure(s) to {} {next_wire}",
                req.failure_count, target.provider
            )
        };
        return EscalationDecision {
            escalate: true,
            needs_human: false,
            next_provider: target.provider.clone(),
            next_model: Some(target.model.clone()),
            next_effort: target.effort.clone(),
            next_wire_model: Some(next_wire),
            reason,
        };
    }

    let reason = if blocked_same_hop {
        format!(
            "next escalation hop matches current model ({provider}/{display_model}); stopping to prevent self-loop"
        )
    } else {
        format!(
            "unrecognized provider/model ({provider}/{display_model}) for escalation; fail-closed for human inspection"
        )
    };
    stay_decision(true, reason)
}

fn contains_any(haystack: &str, needles: &[&str]) -> bool {
    needles.iter().any(|n| haystack.contains(n))
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    text.chars().take(max_chars).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mock_jev(workload: &str, tier: &str, conf: f64, orch: f64) -> JevResponse {
        let mut answers = BTreeMap::new();
        answers.insert(
            "workload".into(),
            JevAnswer::Choice {
                choice: workload.into(),
                confidence: 0.9,
                probabilities: BTreeMap::new(),
            },
        );
        answers.insert(
            "complexity_tier".into(),
            JevAnswer::Choice {
                choice: tier.into(),
                confidence: conf,
                probabilities: BTreeMap::new(),
            },
        );
        answers.insert("use_orchestrator".into(), JevAnswer::Noul { noul: orch });
        JevResponse {
            model: "jev-latest".into(),
            answers,
            usage: None,
            elapsed_ms: 210,
        }
    }

    #[test]
    fn maps_l0_to_l3_with_verified_gemini4_hierarchy() {
        let req = RouteRequest {
            prompt: "test".into(),
            ..Default::default()
        };

        // L0 -> Pi CLI (OpenCode Go DeepSeek Flash)
        let d0 = resolve_from_jev_response(&mock_jev("data_ops", "l0_batch", 0.92, 0.1), &req);
        assert_eq!(d0.tier, RoutingTier::L0);
        assert_eq!(d0.provider, "pi");
        assert_eq!(
            d0.wire_model.as_deref(),
            Some("opencode-go/deepseek-v4.1-flash")
        );

        // L1 -> AGY Helium
        let d1 = resolve_from_jev_response(&mock_jev("engineering", "l1_fast", 0.88, 0.2), &req);
        assert_eq!(d1.tier, RoutingTier::L1);
        assert_eq!(d1.provider, "agy");
        assert_eq!(d1.wire_model.as_deref(), Some("gemini-4-helium-medium"));
        assert_eq!(d1.effort.as_deref(), Some("medium"));

        // L2-Eng -> Pi CLI (OpenCode Go DeepSeek V4.1 Flash)
        let d2_eng =
            resolve_from_jev_response(&mock_jev("engineering", "l2_standard", 0.9, 0.85), &req);
        assert_eq!(d2_eng.tier, RoutingTier::L2);
        assert_eq!(d2_eng.provider, "pi");
        assert_eq!(
            d2_eng.wire_model.as_deref(),
            Some("opencode-go/deepseek-v4.1-flash")
        );
        assert_eq!(d2_eng.effort, None);
        assert!(!d2_eng.quota_adjusted);

        // L2-Research -> AGY Neon (high)
        let d2_res = resolve_from_jev_response(
            &mock_jev("strategy_research", "l2_standard", 0.9, 0.2),
            &req,
        );
        assert_eq!(d2_res.tier, RoutingTier::L2);
        assert_eq!(d2_res.provider, "agy");
        assert_eq!(d2_res.wire_model.as_deref(), Some("gemini-4-neon-high"));
        assert_eq!(d2_res.effort.as_deref(), Some("high"));
        assert!(!d2_res.quota_adjusted);

        // L3 pure deep bug/research -> AGY Carbon high
        let d3 = resolve_from_jev_response(&mock_jev("bug_fix", "l3_deep", 0.94, 0.25), &req);
        assert_eq!(d3.tier, RoutingTier::L3);
        assert_eq!(d3.provider, "agy");
        assert_eq!(d3.wire_model.as_deref(), Some("gemini-4-carbon-high"));

        // L3 architecture + broad implementation -> AGY Orchestrator (Carbon)
        let d3o = resolve_from_jev_response(&mock_jev("engineering", "l3_deep", 0.91, 0.88), &req);
        assert_eq!(d3o.provider, "agy");
        assert_eq!(d3o.wire_model.as_deref(), Some("gemini-pro-orchestrator"));
    }

    #[test]
    fn l0_shifts_to_helium_when_opencode_quota_low() {
        let req = RouteRequest {
            prompt: "清洗 CSV 日志".into(),
            opencode_rolling_remaining_pct: Some(8.0),
            ..Default::default()
        };
        let d = resolve_from_jev_response(&mock_jev("data_ops", "l0_batch", 0.95, 0.1), &req);
        assert!(d.quota_adjusted);
        assert_eq!(d.provider, "agy");
        assert_eq!(d.wire_model.as_deref(), Some("gemini-4-helium-medium"));
        assert_eq!(d.effort.as_deref(), Some("medium"));
    }

    #[test]
    fn l2_engineering_shifts_to_neon_when_opencode_quota_below_25pct_while_l0_stays() {
        let req = RouteRequest {
            prompt: "重构多文件遥测模块".into(),
            opencode_rolling_remaining_pct: Some(20.0),
            ..Default::default()
        };
        let d_l2 =
            resolve_from_jev_response(&mock_jev("engineering", "l2_standard", 0.92, 0.5), &req);
        assert!(d_l2.quota_adjusted);
        assert_eq!(d_l2.provider, "agy");
        assert_eq!(d_l2.wire_model.as_deref(), Some("gemini-4-neon-high"));
        assert_eq!(d_l2.effort.as_deref(), Some("high"));

        let d_l0 = resolve_from_jev_response(&mock_jev("data_ops", "l0_batch", 0.95, 0.1), &req);
        assert!(!d_l0.quota_adjusted);
        assert_eq!(
            d_l0.wire_model.as_deref(),
            Some("opencode-go/deepseek-v4.1-flash")
        );
    }

    #[test]
    fn escalation_ladder_climbs_flash_to_neon_to_carbon_to_human() {
        let step1 = compute_escalation(&EscalationRequest {
            current_provider: "pi".into(),
            current_model: Some("opencode-go/deepseek-v4.1-flash".into()),
            current_effort: None,
            failure_count: 2,
            error_summary: Some("tests still failing".into()),
            broad_implementation: false,
        });
        assert!(step1.escalate);
        assert_eq!(step1.next_provider, "agy");
        assert_eq!(step1.next_wire_model.as_deref(), Some("gemini-4-neon-high"));
        assert_eq!(step1.next_effort.as_deref(), Some("high"));

        let step2 = compute_escalation(&EscalationRequest {
            current_provider: "agy".into(),
            current_model: Some("gemini-4-neon".into()),
            current_effort: Some("high".into()),
            failure_count: 2,
            error_summary: Some("race condition unresolved".into()),
            broad_implementation: false,
        });
        assert!(step2.escalate);
        assert_eq!(step2.next_provider, "agy");
        assert_eq!(
            step2.next_wire_model.as_deref(),
            Some("gemini-4-carbon-high")
        );

        let step3 = compute_escalation(&EscalationRequest {
            current_provider: "agy".into(),
            current_model: Some("gemini-4-carbon".into()),
            current_effort: Some("high".into()),
            failure_count: 2,
            error_summary: None,
            broad_implementation: false,
        });
        assert!(!step3.escalate);
        assert!(step3.needs_human);
    }

    #[test]
    fn heuristic_fallback_routes_typical_workloads() {
        let data = route_heuristic(&RouteRequest {
            prompt: "清理一下 worktree 和 CSV 日志数据整理".into(),
            ..Default::default()
        });
        assert_eq!(data.tier, RoutingTier::L0);
        assert_eq!(data.provider, "pi");
        assert_eq!(
            data.wire_model.as_deref(),
            Some("opencode-go/deepseek-v4.1-flash")
        );

        let arch = route_heuristic(&RouteRequest {
            prompt: "排查撮合引擎里的偶发死锁竞态根因".into(),
            ..Default::default()
        });
        assert_eq!(arch.tier, RoutingTier::L3);
        assert_eq!(arch.wire_model.as_deref(), Some("gemini-4-carbon-high"));
    }

    #[test]
    fn custom_routing_policy_overrides_tiers_and_quota_watermarks() {
        let mut policy = RoutingPolicy::default();
        policy.quota_thresholds.opencode_5h_l0_min_pct = 22.0;
        policy.quota_thresholds.opencode_5h_l2_min_pct = 40.0;
        policy.tiers.l1_default.model = "gemini-4-neon".into();
        policy.tiers.l1_default.effort = Some("medium".into());
        policy.tiers.l1_default.wire_model = Some("gemini-4-neon-medium".into());

        // 20% remaining is above default 15% but below custom 22%, triggering L0 fallback.
        let l0 = resolve_from_jev_response_with_policy(
            &mock_jev("data_ops", "l0_batch", 0.9, 0.1),
            &RouteRequest {
                prompt: "clean logs".into(),
                opencode_rolling_remaining_pct: Some(20.0),
                ..Default::default()
            },
            &policy,
        );
        assert!(l0.quota_adjusted);
        assert_eq!(l0.provider, "agy");
        assert_eq!(l0.wire_model.as_deref(), Some("gemini-4-helium-medium"));

        // Custom L1 target takes effect immediately without code recompilation.
        let l1 = resolve_from_jev_response_with_policy(
            &mock_jev("engineering", "l1_fast", 0.9, 0.1),
            &RouteRequest {
                prompt: "add unit test".into(),
                ..Default::default()
            },
            &policy,
        );
        assert_eq!(l1.wire_model.as_deref(), Some("gemini-4-neon-medium"));

        // Anti-cycle escalation guard: even if L2 fallback has "deepseek" and L3 has "neon",
        // escalation strictly advances without ever self-looping.
        policy.tiers.l2_eng_fallback = crate::engine::routing_policy::RouteTarget {
            provider: "pi".into(),
            model: "opencode-go/deepseek-v4.1-flash".into(),
            effort: None,
            wire_model: Some("opencode-go/deepseek-v4.1-flash".into()),
        };
        policy.tiers.l3_primary = crate::engine::routing_policy::RouteTarget {
            provider: "agy".into(),
            model: "gemini-4-neon".into(),
            effort: Some("high".into()),
            wire_model: Some("gemini-4-neon-high".into()),
        };
        let step1 = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "pi".into(),
                current_model: Some("opencode-go/deepseek-v4.1-flash".into()),
                failure_count: 1,
                ..Default::default()
            },
            &policy,
        );
        assert!(step1.escalate);
        assert_eq!(step1.next_provider, "agy");
        assert_eq!(step1.next_wire_model.as_deref(), Some("gemini-4-neon-high"));

        let step2 = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "agy".into(),
                current_model: Some("gemini-4-neon-high".into()),
                failure_count: 2,
                ..Default::default()
            },
            &policy,
        );
        assert!(!step2.escalate);
        assert!(step2.needs_human);
    }

    #[test]
    fn exact_escalation_table_and_unconditional_anti_loop_guard() {
        let default_policy = RoutingPolicy::default();

        // 1. `pi + google-ai-ultra/gemini-4-neon` classifies as `L2High` -> escalates to L3 Carbon.
        let pi_neon = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "pi".into(),
                current_model: Some("google-ai-ultra/gemini-4-neon".into()),
                failure_count: 1,
                broad_implementation: false,
                ..Default::default()
            },
            &default_policy,
        );
        assert!(pi_neon.escalate);
        assert!(!pi_neon.needs_human);
        assert_eq!(pi_neon.next_provider, "agy");
        assert_eq!(
            pi_neon.next_wire_model.as_deref(),
            Some("gemini-4-carbon-high")
        );

        // If a custom policy pins `l3_primary` to `pi + gemini-4-neon`, `is_same_hop` prevents self-loop.
        let mut custom_same_top = default_policy.clone();
        custom_same_top.tiers.l3_primary = RouteTarget {
            provider: "pi".into(),
            model: "gemini-4-neon".into(),
            effort: None,
            wire_model: Some("google-ai-ultra/gemini-4-neon".into()),
        };
        let pi_neon_loop_blocked = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "pi".into(),
                current_model: Some("google-ai-ultra/gemini-4-neon".into()),
                failure_count: 1,
                ..Default::default()
            },
            &custom_same_top,
        );
        assert!(!pi_neon_loop_blocked.escalate);
        assert!(pi_neon_loop_blocked.needs_human);

        // 2. `pi + None` resolves via `policy.default_model_for("pi")` (with `PI_DEFAULT_MODEL` fallback)
        // and never self-loops even when `l2_mid` and `top` point back to `pi / deepseek-v4.1-flash`.
        let pi_none = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "pi".into(),
                current_model: None,
                failure_count: 1,
                ..Default::default()
            },
            &default_policy,
        );
        assert!(pi_none.escalate);
        assert_eq!(pi_none.next_provider, "agy");
        assert_eq!(
            pi_none.next_wire_model.as_deref(),
            Some("gemini-4-neon-high")
        );

        let mut empty_pi_default = default_policy.clone();
        empty_pi_default
            .providers
            .get_mut("pi")
            .unwrap()
            .default_model
            .clear();
        empty_pi_default.tiers.l2_eng_fallback = RouteTarget {
            provider: "pi".into(),
            model: "opencode-go/deepseek-v4.1-flash".into(),
            effort: None,
            wire_model: Some("opencode-go/deepseek-v4.1-flash".into()),
        };
        empty_pi_default.tiers.l3_primary = RouteTarget {
            provider: "pi".into(),
            model: "deepseek-v4.1-flash".into(),
            effort: None,
            wire_model: Some("opencode-go/deepseek-v4.1-flash".into()),
        };
        let pi_none_cycle = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "pi".into(),
                current_model: None,
                failure_count: 2,
                ..Default::default()
            },
            &empty_pi_default,
        );
        assert!(!pi_none_cycle.escalate);
        assert!(pi_none_cycle.needs_human);

        // Same-base cycle halting across `@effort` (non-AGY) and `-effort` (AGY):
        // `strip_agy_effort_suffix` only applies when `provider == "agy"`.
        assert_eq!(
            canonical_base_model("agy", "claude-sonnet-5-5-high"),
            "claude-sonnet-5-5"
        );
        assert_eq!(
            canonical_base_model("claude", "claude-sonnet-5-5-high"),
            "claude-sonnet-5-5-high"
        );
        assert_eq!(
            canonical_base_model("pi", "opencode-go/custom-flash-max"),
            "custom-flash-max"
        );

        let mut claude_cycle_policy = default_policy.clone();
        claude_cycle_policy.tiers.l2_eng_fallback = RouteTarget {
            provider: "claude".into(),
            model: "claude-sonnet-5-5@medium".into(),
            effort: Some("medium".into()),
            wire_model: Some("claude-sonnet-5-5@medium".into()),
        };
        claude_cycle_policy.tiers.l3_primary = RouteTarget {
            provider: "claude".into(),
            model: "claude-sonnet-5-5@high".into(),
            effort: Some("high".into()),
            wire_model: Some("claude-sonnet-5-5@high".into()),
        };
        let claude_cycle = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "claude".into(),
                current_model: Some("claude-sonnet-5-5".into()),
                failure_count: 2,
                ..Default::default()
            },
            &claude_cycle_policy,
        );
        assert!(!claude_cycle.escalate);
        assert!(claude_cycle.needs_human);
        assert_eq!(claude_cycle.next_provider, "claude");
        assert_eq!(
            claude_cycle.next_model.as_deref(),
            Some("claude-sonnet-5-5")
        );

        // `l3_orchestrator` with `escalate == false` must echo `gemini-pro-orchestrator`
        // rather than overwriting `next_model`/`next_wire_model` with `l3_primary`, while an
        // empty current provider/model falls back to `ceiling` (`l3_primary`).
        let orch_stay = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "agy".into(),
                current_model: Some("gemini-pro-orchestrator".into()),
                current_effort: None,
                failure_count: 2,
                broad_implementation: true,
                ..Default::default()
            },
            &default_policy,
        );
        assert!(!orch_stay.escalate);
        assert!(orch_stay.needs_human);
        assert_eq!(orch_stay.next_provider, "agy");
        assert_eq!(
            orch_stay.next_model.as_deref(),
            Some("gemini-pro-orchestrator")
        );
        assert_eq!(orch_stay.next_effort, None);
        assert_eq!(
            orch_stay.next_wire_model.as_deref(),
            Some("gemini-pro-orchestrator")
        );

        let empty_fallback = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: String::new(),
                current_model: None,
                failure_count: 2,
                ..Default::default()
            },
            &default_policy,
        );
        assert!(!empty_fallback.escalate);
        assert!(empty_fallback.needs_human);
        assert_eq!(empty_fallback.next_provider, "agy");
        assert_eq!(
            empty_fallback.next_wire_model.as_deref(),
            Some("gemini-4-carbon-high")
        );

        // 3. `claude + claude-opus-5-5` (and `agy + claude-opus-5-5-high` / `gemini-pro-orchestrator-argon`)
        // must stop at L3Ceiling (`needs_human = true`) instead of downgrading via unconditional `provider == "claude"`.
        for (prov, mdl) in [
            ("claude", "claude-opus-5-5"),
            ("agy", "claude-opus-5-5-high"),
            ("agy", "gemini-pro-orchestrator-argon"),
        ] {
            let dec = compute_escalation_with_policy(
                &EscalationRequest {
                    current_provider: prov.into(),
                    current_model: Some(mdl.into()),
                    failure_count: 1,
                    ..Default::default()
                },
                &default_policy,
            );
            assert!(
                !dec.escalate && dec.needs_human,
                "{prov}/{mdl} must not downgrade"
            );
            assert!(dec.reason.contains("top-tier L3"));
        }

        // `claude + claude-sonnet-5-5` and `agy + gemini-pro-orchestrator-neon` escalate cleanly.
        let sonnet = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "claude".into(),
                current_model: Some("claude-sonnet-5-5".into()),
                failure_count: 1,
                ..Default::default()
            },
            &default_policy,
        );
        assert!(sonnet.escalate);
        assert_eq!(
            sonnet.next_wire_model.as_deref(),
            Some("gemini-4-neon-high")
        );

        let orch_neon = compute_escalation_with_policy(
            &EscalationRequest {
                current_provider: "agy".into(),
                current_model: Some("gemini-pro-orchestrator-neon".into()),
                failure_count: 1,
                ..Default::default()
            },
            &default_policy,
        );
        assert!(orch_neon.escalate);
        assert_eq!(
            orch_neon.next_wire_model.as_deref(),
            Some("gemini-4-carbon-high")
        );

        // 4. Unknown models (including substring-trap names containing "deepseek" or "neon")
        // fail closed with `escalate = false, needs_human = true`.
        for (prov, unknown_mdl) in [
            ("agy", "custom-neon-experimental"),
            ("pi", "opencode-go/deepseek-mystery-99"),
            ("claude", "claude-unknown-model"),
            ("unknown", "gemini-4-helium"),
        ] {
            let dec = compute_escalation_with_policy(
                &EscalationRequest {
                    current_provider: prov.into(),
                    current_model: Some(unknown_mdl.into()),
                    failure_count: 2,
                    ..Default::default()
                },
                &default_policy,
            );
            assert!(
                !dec.escalate && dec.needs_human,
                "unknown {prov}/{unknown_mdl} must fail closed"
            );
            assert!(dec.reason.contains("fail-closed"));
        }
    }
}
