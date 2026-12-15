//! System 1 (JEV) task routing and dynamic escalation policy.
//!
//! Aligns Loop's execution routing with Pi CLI (OpenCode Go DeepSeek V4.1 Flash ONLY)
//! and AGY CLI (all Gemini 4 / Claude models; Pi's Gemini 4 third-party pool is exhausted / 429):
//! - **L0 (Batch / Housekeeping)**: `pi` CLI · `opencode-go/deepseek-v4.1-flash`
//!   (falls back to `agy` · `gemini-4-hydrogen-medium` when OpenCode 5h quota < 15%)
//! - **L1 (Fast Everyday Coding)**: `agy` CLI · `gemini-4-hydrogen` (`medium` / `high`)
//! - **L2-Eng (Engineering / BugFix / DataOps / General)**: `pi` CLI · `opencode-go/deepseek-v4.1-flash`
//!   (falls back to `agy` · `gemini-4-neon-high` when OpenCode 5h quota < 25%)
//! - **L2-Research (StrategyResearch)**: `agy` CLI · `gemini-4-neon-high` (`high`)
//! - **L3 (Deepest Bugs / Architecture / Strategy Research)**: `agy` CLI · `gemini-4-carbon-high` (`high`)
//!   or `gemini-pro-orchestrator` (Carbon planner + Hydrogen executor)

use super::jev::{JevAnswer, JevClient, JevQuestion, JevResponse, NoulCriteria};
use crate::engine::Result;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::BTreeMap;

/// OpenCode Go 5h rolling remaining percentage below which L0 tasks shift to AGY Hydrogen.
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

#[derive(Clone, Debug, Serialize, Deserialize)]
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
            instructions: json!("Classify the primary workload type of this engineering/research task."),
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
            instructions: json!("Assign the complexity tier (L0..L3) to pick the optimal model tier."),
            criteria: tier_criteria,
        },
    );

    questions.insert(
        "use_orchestrator".to_owned(),
        JevQuestion::Noul {
            instructions: json!("Does this task combine multi-step planning with broad multi-file code edits and test loops where pairing a Carbon Planner with a fast Executor (Hydrogen) is better than a single monolithic reasoning model?"),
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

    let mut decision = materialize_tier(
        tier,
        workload,
        use_orchestrator,
        confidence,
        req.opencode_rolling_remaining_pct,
        "jev",
        resp.elapsed_ms,
    );
    decision.reason = format!(
        "{} (jev={}, conf={confidence:.2}, orch={orch_prob:.2}, {}ms)",
        decision.reason, resp.model, resp.elapsed_ms
    );
    decision
}

/// Deterministic offline fallback when JEV API key is absent or unreachable.
pub fn route_heuristic(req: &RouteRequest) -> RouteDecision {
    let lower = req.prompt.to_ascii_lowercase();

    let is_strategy = contains_any(
        &lower,
        &[
            "策略", "因子", "回测", "alpha", "sharpe", "滑点", "微结构", "盘口", "归因",
            "leadmm", "backtest", "signal", "strategy",
        ],
    );
    let is_l3_deep = contains_any(
        &lower,
        &[
            "架构设计", "底层架构", "从零设计", "死锁", "竞态", "内存泄漏", "根因",
            "疑难", "并发", "状态机", "安全审计", "race condition", "deadlock",
            "architecture", "root cause", "memory leak",
        ],
    );
    let is_bug = contains_any(
        &lower,
        &["bug", "报错", "修复", "崩溃", "crash", "panic", "失败", "error", "异常", "修一下"],
    );
    let is_data_ops = contains_any(
        &lower,
        &[
            "数据整理", "清洗", "csv", "parquet", "日志", "统计", "清理", "worktree",
            "同步", "磁盘", "目录", "git status", "cleanup", "etl",
        ],
    );
    let is_l1_fast = contains_any(
        &lower,
        &[
            "单测", "unit test", "文档", "readme", "配置", "升级依赖", "typo",
            "格式化", "文案", "微调", "小改",
        ],
    );
    let broad_impl = contains_any(
        &lower,
        &["重构", "多文件", "跨模块", "完整实现", "端到端", "refactor", "implement", "迁移"],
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
    materialize_tier(
        tier,
        workload,
        use_orchestrator,
        0.65,
        req.opencode_rolling_remaining_pct,
        "heuristic_fallback",
        0,
    )
}

fn materialize_tier(
    tier: RoutingTier,
    workload: WorkloadKind,
    use_orchestrator: bool,
    confidence: f64,
    opencode_rolling_remaining_pct: Option<f64>,
    source: &str,
    elapsed_ms: u64,
) -> RouteDecision {
    let mut quota_adjusted = false;

    let (provider, model, effort, wire_model, reason) = match tier {
        RoutingTier::L0 => {
            if opencode_rolling_remaining_pct
                .is_some_and(|rem| rem < OPENCODE_ROLLING_MIN_REMAINING_PCT)
            {
                quota_adjusted = true;
                (
                    "agy".to_owned(),
                    Some("gemini-4-hydrogen".to_owned()),
                    Some("medium".to_owned()),
                    Some("gemini-4-hydrogen-medium".to_owned()),
                    "L0 shifted to AGY Gemini 4 Hydrogen (medium) due to low OpenCode Go 5h quota"
                        .to_owned(),
                )
            } else {
                (
                    "pi".to_owned(),
                    Some("opencode-go/deepseek-v4.1-flash".to_owned()),
                    None,
                    Some("opencode-go/deepseek-v4.1-flash".to_owned()),
                    "L0 batch/housekeeping routed to Pi CLI (OpenCode Go DeepSeek V4.1 Flash)"
                        .to_owned(),
                )
            }
        }
        RoutingTier::L1 => {
            let (eff, wire) = if workload == WorkloadKind::BugFix {
                ("high", "gemini-4-hydrogen-high")
            } else {
                ("medium", "gemini-4-hydrogen-medium")
            };
            (
                "agy".to_owned(),
                Some("gemini-4-hydrogen".to_owned()),
                Some(eff.to_owned()),
                Some(wire.to_owned()),
                format!("L1 fast execution routed to AGY Gemini 4 Hydrogen ({eff})"),
            )
        }
        RoutingTier::L2 => {
            if workload == WorkloadKind::StrategyResearch {
                (
                    "agy".to_owned(),
                    Some("gemini-4-neon".to_owned()),
                    Some("high".to_owned()),
                    Some("gemini-4-neon-high".to_owned()),
                    "L2 strategy research routed to AGY Gemini 4 Neon (high)".to_owned(),
                )
            } else if opencode_rolling_remaining_pct
                .is_some_and(|rem| rem < OPENCODE_L2_MIN_REMAINING_PCT)
            {
                quota_adjusted = true;
                (
                    "agy".to_owned(),
                    Some("gemini-4-neon".to_owned()),
                    Some("high".to_owned()),
                    Some("gemini-4-neon-high".to_owned()),
                    "L2 engineering shifted to AGY Gemini 4 Neon (high) due to low OpenCode Go 5h quota"
                        .to_owned(),
                )
            } else {
                (
                    "pi".to_owned(),
                    Some("opencode-go/deepseek-v4.1-flash".to_owned()),
                    None,
                    Some("opencode-go/deepseek-v4.1-flash".to_owned()),
                    "L2 engineering/bugfix routed to Pi CLI (OpenCode Go DeepSeek V4.1 Flash)"
                        .to_owned(),
                )
            }
        }
        RoutingTier::L3 => {
            if use_orchestrator {
                (
                    "agy".to_owned(),
                    Some("gemini-pro-orchestrator".to_owned()),
                    None,
                    Some("gemini-pro-orchestrator".to_owned()),
                    "L3 deep architecture + broad implementation routed to AGY Orchestrator (Carbon + Hydrogen)".to_owned(),
                )
            } else {
                (
                    "agy".to_owned(),
                    Some("gemini-4-carbon".to_owned()),
                    Some("high".to_owned()),
                    Some("gemini-4-carbon-high".to_owned()),
                    "L3 deepest reasoning/bug/research routed to AGY Gemini 4 Carbon (high)"
                        .to_owned(),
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

/// Deterministic escalation ladder when a task fails or stalls.
/// - `pi` (`opencode-go/deepseek-v4.1-flash`) / `claude` / `gemini-4-hydrogen` -> `agy` `gemini-4-neon-high` (`high`)
/// - `gemini-4-neon` / `Orchestrator (Neon)` -> `agy` `gemini-4-carbon-high` (or `Orchestrator (Carbon)`)
/// - `gemini-4-carbon` / `Orchestrator (Carbon)` -> already at ceiling, escalate to human
pub fn compute_escalation(req: &EscalationRequest) -> EscalationDecision {
    let provider = req.current_provider.trim().to_ascii_lowercase();
    let model = req
        .current_model
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();

    if req.failure_count < 1 {
        return EscalationDecision {
            escalate: false,
            needs_human: false,
            next_provider: provider,
            next_model: req.current_model.clone(),
            next_effort: req.current_effort.clone(),
            next_wire_model: req.current_model.clone(),
            reason: "no failures recorded; stay on current tier".to_owned(),
        };
    }

    if provider == "claude" || model.contains("hydrogen") || model.contains("deepseek") {
        return EscalationDecision {
            escalate: true,
            needs_human: false,
            next_provider: "agy".to_owned(),
            next_model: Some("gemini-4-neon".to_owned()),
            next_effort: Some("high".to_owned()),
            next_wire_model: Some("gemini-4-neon-high".to_owned()),
            reason: format!(
                "escalated from {provider}/{} after {} failure(s) to AGY Gemini 4 Neon (high)",
                if model.is_empty() { "default" } else { &model },
                req.failure_count
            ),
        };
    }

    if model.contains("neon") {
        let (next_model, next_effort, next_wire) = if req.broad_implementation {
            (
                "gemini-pro-orchestrator".to_owned(),
                None,
                "gemini-pro-orchestrator".to_owned(),
            )
        } else {
            (
                "gemini-4-carbon".to_owned(),
                Some("high".to_owned()),
                "gemini-4-carbon-high".to_owned(),
            )
        };
        return EscalationDecision {
            escalate: true,
            needs_human: false,
            next_provider: "agy".to_owned(),
            next_model: Some(next_model),
            next_effort,
            next_wire_model: Some(next_wire.clone()),
            reason: format!(
                "escalated from Neon after {} failure(s) to top-tier Carbon ({next_wire})",
                req.failure_count
            ),
        };
    }

    EscalationDecision {
        escalate: false,
        needs_human: true,
        next_provider: "agy".to_owned(),
        next_model: Some("gemini-4-carbon".to_owned()),
        next_effort: Some("high".to_owned()),
        next_wire_model: Some("gemini-4-carbon-high".to_owned()),
        reason: "already at top-tier Gemini 4 Carbon; needs human inspection".to_owned(),
    }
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

        // L1 -> AGY Hydrogen
        let d1 = resolve_from_jev_response(&mock_jev("engineering", "l1_fast", 0.88, 0.2), &req);
        assert_eq!(d1.tier, RoutingTier::L1);
        assert_eq!(d1.provider, "agy");
        assert_eq!(d1.wire_model.as_deref(), Some("gemini-4-hydrogen-medium"));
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
            &mock_jev("strategy_research", "l2_standard", 0.9, 0.2), &req,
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
    fn l0_shifts_to_hydrogen_when_opencode_quota_low() {
        let req = RouteRequest {
            prompt: "清洗 CSV 日志".into(),
            opencode_rolling_remaining_pct: Some(8.0),
            ..Default::default()
        };
        let d = resolve_from_jev_response(&mock_jev("data_ops", "l0_batch", 0.95, 0.1), &req);
        assert!(d.quota_adjusted);
        assert_eq!(d.provider, "agy");
        assert_eq!(d.wire_model.as_deref(), Some("gemini-4-hydrogen-medium"));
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
}
