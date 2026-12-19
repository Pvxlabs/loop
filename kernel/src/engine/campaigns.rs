//! Multi-round autonomous research Campaign controller, Staged Funnel,
//! Git Worktree parallel arm isolation, and independent Researcher + Critic
//! audit loop.
//!
//! Strictly opt-in: ordinary single-turn tasks never enter this state machine.
//! Only tasks registered in `campaign_rounds` trigger `on_task_finished`.

use crate::engine::{
    Result, Store, experiments,
    model::{self, CampaignRoundRow, CampaignRow},
    store::{CampaignCreate, CampaignRoundCreate, SubmitRequest},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
};

const MAX_DIFF_BYTES: usize = 12 * 1024;
const WORKTREE_SUBDIR: &str = ".loop/worktrees";

// ---------------------------------------------------------------------------
// 1. Staged Funnel definitions
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct FunnelStage {
    pub stage: i64,
    pub name: String,
    pub objective: String,
}

pub fn default_funnel_stages() -> Vec<FunnelStage> {
    vec![
        FunnelStage {
            stage: 1,
            name: "fast_screen".into(),
            objective: "Stage 1 Fast Screen (2–3 min): test the hypothesis on a representative subset and verify directional edge before heavy compute.".into(),
        },
        FunnelStage {
            stage: 2,
            name: "full_stress_b".into(),
            objective: "Stage 2 Full + Stress B: run full window with latency stress (2.5ms) and inflight/gate checks.".into(),
        },
        FunnelStage {
            stage: 3,
            name: "oos_verify".into(),
            objective: "Stage 3 OOS Verification: verify out-of-sample stability, zero look-ahead bias, and live assumption parity before requesting PROMOTE.".into(),
        },
    ]
}

pub fn load_funnel_stages(campaign: &CampaignRow) -> Vec<FunnelStage> {
    if let Some(raw) = campaign.funnel_stages_json.as_deref()
        && let Ok(stages) = serde_json::from_str::<Vec<FunnelStage>>(raw)
        && !stages.is_empty()
    {
        return stages;
    }
    default_funnel_stages()
}

pub fn stage_for(stages: &[FunnelStage], stage_num: i64) -> Option<&FunnelStage> {
    stages
        .iter()
        .find(|s| s.stage == stage_num)
        .or_else(|| stages.last())
}

// ---------------------------------------------------------------------------
// 2. Structured Decision Protocol (Researcher) & Verdict Protocol (Critic)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DecisionAction {
    RunNext,
    MutateCode,
    Promote,
    StopNoGo,
}

impl DecisionAction {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::RunNext => "RUN_NEXT",
            Self::MutateCode => "MUTATE_CODE",
            Self::Promote => "PROMOTE",
            Self::StopNoGo => "STOP_NOGO",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_uppercase().as_str() {
            "RUN_NEXT" | "CONTINUE" | "ITERATE" => Some(Self::RunNext),
            "MUTATE_CODE" | "MUTATE" | "BRANCH" => Some(Self::MutateCode),
            "PROMOTE" | "READY" | "APPROVE" => Some(Self::Promote),
            "STOP_NOGO" | "STOP" | "NO_GO" | "NOGO" | "ABORT" => Some(Self::StopNoGo),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct ParallelArmSpec {
    pub id: String,
    #[serde(default)]
    pub hypothesis: Option<String>,
    pub prompt: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CampaignDecision {
    pub action: DecisionAction,
    pub hypothesis: Option<String>,
    pub next_prompt: Option<String>,
    pub reason: Option<String>,
    pub advance_stage: bool,
    pub metric_value: Option<f64>,
    pub arms: Vec<ParallelArmSpec>,
    pub raw_json: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CriticVerdict {
    pub passed: bool,
    pub summary: String,
    pub findings: Vec<String>,
    pub raw_json: String,
}

/// Extract the last fenced code block with the given language tag (e.g.
/// ```` ```loop-decision ```` or ```` ```loop-critic ````).
fn extract_fenced_json(text: &str, tag: &str) -> Option<String> {
    let fence = format!("```{tag}");
    let mut best: Option<String> = None;
    let mut search = text;
    while let Some(start) = search.find(&fence) {
        let after_tag = &search[start + fence.len()..];
        let Some(nl) = after_tag.find('\n') else {
            break;
        };
        let body_start = &after_tag[nl + 1..];
        if let Some(end) = body_start.find("```") {
            let candidate = body_start[..end].trim();
            if !candidate.is_empty() {
                best = Some(candidate.to_owned());
            }
            search = &body_start[end + 3..];
        } else {
            break;
        }
    }
    best
}

fn extract_inline_marker(text: &str, prefix: &str) -> Option<String> {
    for line in text.lines().rev() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            let candidate = rest.trim();
            if candidate.starts_with('{') && candidate.ends_with('}') {
                return Some(candidate.to_owned());
            }
        }
    }
    None
}

/// Parse the Researcher's structured end-of-round decision from `result_text`.
pub fn parse_decision(result_text: &str) -> Option<CampaignDecision> {
    let raw = extract_fenced_json(result_text, "loop-decision")
        .or_else(|| extract_inline_marker(result_text, "LOOP_DECISION:"))?;
    let value: Value = serde_json::from_str(&raw).ok()?;
    let action_str = value.get("action")?.as_str()?;
    let action = DecisionAction::parse(action_str)?;
    let hypothesis = value
        .get("hypothesis")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let next_prompt = value
        .get("next_prompt")
        .or_else(|| value.get("prompt"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let reason = value
        .get("reason")
        .or_else(|| value.get("attribution"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let advance_stage = value
        .get("advance_stage")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let metric_value = value
        .get("metric_value")
        .or_else(|| value.get("metric"))
        .and_then(Value::as_f64)
        .filter(|v| v.is_finite());
    let arms = value
        .get("arms")
        .and_then(|v| serde_json::from_value::<Vec<ParallelArmSpec>>(v.clone()).ok())
        .unwrap_or_default()
        .into_iter()
        .filter(|arm| !arm.id.trim().is_empty() && !arm.prompt.trim().is_empty())
        .collect();

    Some(CampaignDecision {
        action,
        hypothesis,
        next_prompt,
        reason,
        advance_stage,
        metric_value,
        arms,
        raw_json: raw,
    })
}

/// Parse the independent Critic's audit verdict. Fail-closed: if the Critic
/// omits or corrupts the structured block, it is treated as `REJECT`.
pub fn parse_critic_verdict(result_text: &str) -> CriticVerdict {
    let raw = extract_fenced_json(result_text, "loop-critic")
        .or_else(|| extract_inline_marker(result_text, "LOOP_CRITIC:"));
    let Some(raw) = raw else {
        return CriticVerdict {
            passed: false,
            summary: "Critic output missing ```loop-critic JSON verdict block.".into(),
            findings: vec!["CRITIC_VERDICT_MISSING".into()],
            raw_json: json!({"verdict": "REJECT", "reason": "CRITIC_VERDICT_MISSING"}).to_string(),
        };
    };
    let Ok(value) = serde_json::from_str::<Value>(&raw) else {
        return CriticVerdict {
            passed: false,
            summary: "Critic ```loop-critic block was not valid JSON.".into(),
            findings: vec!["CRITIC_VERDICT_INVALID_JSON".into()],
            raw_json: json!({"verdict": "REJECT", "reason": "CRITIC_VERDICT_INVALID_JSON"})
                .to_string(),
        };
    };
    let verdict_str = value
        .get("verdict")
        .and_then(Value::as_str)
        .unwrap_or("REJECT")
        .trim()
        .to_ascii_uppercase();
    let passed = verdict_str == "PASS";
    let summary = value
        .get("summary")
        .or_else(|| value.get("reason"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(if passed {
            "Critic audit passed."
        } else {
            "Critic audit rejected promotion."
        })
        .to_owned();
    let findings = value
        .get("findings")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    CriticVerdict {
        passed,
        summary,
        findings,
        raw_json: raw,
    }
}

// ---------------------------------------------------------------------------
// 3. Git Worktree Isolation (Parallel Exploration & Clean Rollback)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct WorktreeAllocation {
    pub path: PathBuf,
    pub branch: String,
}

fn sanitize_slug(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(32));
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
            out.push(ch.to_ascii_lowercase());
        } else if !out.ends_with('-') {
            out.push('-');
        }
        if out.len() >= 32 {
            break;
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "arm".into()
    } else {
        trimmed.to_owned()
    }
}

/// Returns true when `workspace` is inside a Git working tree.
pub fn is_git_repo(workspace: &Path) -> bool {
    Command::new("git")
        .args(["rev-parse", "--is-inside-work-tree"])
        .current_dir(workspace)
        .output()
        .map(|out| out.status.success() && String::from_utf8_lossy(&out.stdout).trim() == "true")
        .unwrap_or(false)
}

/// Allocate an isolated git worktree for a standalone task under
/// `<repo>/.loop/worktrees/tasks/<task_ref>` on branch `loop-task/<short_ref>`.
pub fn create_task_worktree(repo_workspace: &Path, task_ref: &str) -> Result<WorktreeAllocation> {
    if !is_git_repo(repo_workspace) {
        return Err("WORKTREE_REQUIRES_GIT_REPO".into());
    }
    let slug = sanitize_slug(task_ref);
    let short_ref: String = slug.chars().take(16).collect();
    let branch = format!("loop-task/{short_ref}");
    let root = repo_workspace.join(WORKTREE_SUBDIR).join("tasks");
    fs::create_dir_all(&root).map_err(|_| "WORKTREE_DIR_CREATE_FAILED".to_owned())?;
    let target = root.join(&slug);
    if target.exists() {
        if target.join(".git").exists() {
            return Ok(WorktreeAllocation {
                path: target,
                branch,
            });
        }
        let _ = fs::remove_dir_all(&target);
    }

    let output = Command::new("git")
        .args([
            "worktree",
            "add",
            "-B",
            &branch,
            target.to_string_lossy().as_ref(),
            "HEAD",
        ])
        .current_dir(repo_workspace)
        .output()
        .map_err(|e| format!("WORKTREE_GIT_EXEC_FAILED:{e}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_owned();
        return Err(format!("WORKTREE_CREATE_FAILED:{stderr}"));
    }
    Ok(WorktreeAllocation {
        path: target,
        branch,
    })
}

/// Allocate an isolated git worktree under `<repo>/.loop/worktrees/<cmp>/<arm>`
/// on a dedicated branch `loop/<short_cmp>/<arm>`. Because each arm gets a
/// distinct workspace directory, the scheduler's workspace exclusion lock
/// naturally lets multiple arms run concurrently on P620 without colliding.
pub fn create_worktree(
    repo_workspace: &Path,
    campaign_ref: &str,
    arm_slug: &str,
) -> Result<WorktreeAllocation> {
    let slug = sanitize_slug(arm_slug);
    let short_cmp: String = campaign_ref.chars().take(12).collect();
    let branch = format!("loop/{short_cmp}/{slug}");
    let root = repo_workspace.join(WORKTREE_SUBDIR).join(campaign_ref);
    fs::create_dir_all(&root).map_err(|_| "WORKTREE_DIR_CREATE_FAILED".to_owned())?;
    let target = root.join(&slug);
    if target.exists() {
        // Reuse if already a valid git worktree.
        if target.join(".git").exists() {
            return Ok(WorktreeAllocation {
                path: target,
                branch,
            });
        }
        let _ = fs::remove_dir_all(&target);
    }

    let output = Command::new("git")
        .args([
            "worktree",
            "add",
            "-B",
            &branch,
            &target.to_string_lossy(),
            "HEAD",
        ])
        .current_dir(repo_workspace)
        .output()
        .map_err(|_| "WORKTREE_GIT_UNAVAILABLE".to_owned())?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("WORKTREE_CREATE_FAILED:{}", stderr.trim()));
    }
    let canonical = fs::canonicalize(&target).unwrap_or(target);
    Ok(WorktreeAllocation {
        path: canonical,
        branch,
    })
}

/// Remove a single allocated git worktree safely.
pub fn remove_worktree(repo_workspace: &Path, worktree_path: &Path) -> Result<()> {
    let _ = Command::new("git")
        .args([
            "worktree",
            "remove",
            "--force",
            &worktree_path.to_string_lossy(),
        ])
        .current_dir(repo_workspace)
        .output();
    if worktree_path.exists() {
        let _ = fs::remove_dir_all(worktree_path);
    }
    let _ = Command::new("git")
        .args(["worktree", "prune"])
        .current_dir(repo_workspace)
        .output();
    Ok(())
}

/// Clean up every worktree created for `campaign_ref`.
pub fn cleanup_campaign_worktrees(repo_workspace: &Path, campaign_ref: &str) -> usize {
    let root = repo_workspace.join(WORKTREE_SUBDIR).join(campaign_ref);
    let mut removed = 0usize;
    if let Ok(entries) = fs::read_dir(&root) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                let _ = remove_worktree(repo_workspace, &path);
                removed += 1;
            }
        }
    }
    let _ = fs::remove_dir_all(&root);
    removed
}

/// Collect bounded `git status --short` + `git diff` from a workspace or
/// worktree for the independent Critic audit prompt.
pub fn collect_git_diff(workspace: &Path) -> String {
    let status = Command::new("git")
        .args(["status", "--short"])
        .current_dir(workspace)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .unwrap_or_default();
    let diff = Command::new("git")
        .args(["diff", "HEAD"])
        .current_dir(workspace)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default();

    let mut out = String::new();
    if !status.is_empty() {
        out.push_str("git status --short:\n");
        out.push_str(&status);
        out.push('\n');
    }
    if !diff.is_empty() {
        out.push_str("\ngit diff HEAD:\n");
        if diff.len() > MAX_DIFF_BYTES {
            let mut end = MAX_DIFF_BYTES;
            while !diff.is_char_boundary(end) {
                end -= 1;
            }
            out.push_str(&diff[..end]);
            out.push_str("\n…[diff truncated]");
        } else {
            out.push_str(&diff);
        }
    }
    if out.is_empty() {
        "(working tree clean — no uncommitted code changes)".into()
    } else {
        out
    }
}

// ---------------------------------------------------------------------------
// 4. Campaign Lifecycle & State Machine Controller
// ---------------------------------------------------------------------------

/// Start a new Campaign and enqueue Round 1 Researcher task.
pub fn start_campaign(store: &Store, req: CampaignCreate) -> Result<(CampaignRow, model::TaskRow)> {
    let campaign = store.create_campaign(req)?;
    let stages = load_funnel_stages(&campaign);
    let stage = stage_for(&stages, campaign.current_stage);
    let prompt = compose_researcher_prompt(&campaign, 1, stage, None, None, None);
    let task = store.submit(SubmitRequest {
        provider: campaign.provider.clone(),
        workspace: campaign.workspace.clone(),
        prompt,
        title: Some(format!(
            "[Campaign R1/S{}] {}",
            campaign.current_stage, campaign.title
        )),
        project: Some(campaign.project.clone()),
        model: campaign.model.clone(),
        parent_task_id: None,
        execution_mode: Some(campaign.execution_mode.clone()),
        tmux_tag: None,
        continue_session: false,
        capsule_id: None,
        callback_chat: None,
    })?;
    store.record_campaign_round(&CampaignRoundCreate {
        campaign_ref: campaign.campaign_ref.clone(),
        round_num: 1,
        stage: campaign.current_stage,
        role: model::CAMPAIGN_ROLE_RESEARCHER.into(),
        task_ref: task.task_ref.clone(),
        worktree_path: None,
        git_branch: None,
    })?;
    let updated = store.update_campaign_progress(
        &campaign.campaign_ref,
        model::CAMPAIGN_RUNNING,
        1,
        campaign.current_stage,
        campaign.no_improve_streak,
        campaign.best_metric,
        campaign.best_exp_ref.as_deref(),
        Some(&task.task_ref),
        None,
        None,
        None,
    )?;
    Ok((updated, task))
}

/// Passive hook invoked right after `Store::finish` completes any task.
/// Non-campaign tasks return immediately after one indexed lookup.
pub fn on_task_finished(store: &Store, task_ref: &str) -> Result<()> {
    let Some(round) = store.get_campaign_round_by_task(task_ref)? else {
        return Ok(());
    };
    if round.completed_at.is_some() {
        return Ok(());
    }
    let Some(campaign) = store.get_campaign(&round.campaign_ref)? else {
        return Ok(());
    };
    if model::campaign_terminal(&campaign.state) {
        return Ok(());
    }
    let Some(task) = store.get_task(task_ref)? else {
        return Ok(());
    };
    if !matches!(
        task.state.as_str(),
        model::TASK_COMPLETED | model::TASK_FAILED | model::TASK_CANCELLED
    ) {
        return Ok(());
    }
    if round.role == model::CAMPAIGN_ROLE_CRITIC {
        handle_critic_finished(store, &campaign, &round, &task)
    } else {
        handle_researcher_finished(store, &campaign, &round, &task)
    }
}

/// Reconcile a single campaign if any uncompleted round's task already reached
/// a terminal state (`COMPLETED`, `FAILED`, or `CANCELLED`) without firing
/// `on_task_finished` (e.g. via `set_manual_tmux_state` or an engine restart).
pub fn reconcile_campaign(store: &Store, campaign_ref: &str) -> Result<CampaignRow> {
    let campaign = store
        .get_campaign(campaign_ref)?
        .ok_or_else(|| "CAMPAIGN_NOT_FOUND".to_owned())?;
    if model::campaign_terminal(&campaign.state) {
        return Ok(campaign);
    }
    let rounds = store.list_campaign_rounds(&campaign.campaign_ref)?;
    for round in rounds.iter().filter(|r| r.completed_at.is_none()) {
        if let Some(task) = store.get_task(&round.task_ref)?
            && matches!(
                task.state.as_str(),
                model::TASK_COMPLETED | model::TASK_FAILED | model::TASK_CANCELLED
            )
        {
            on_task_finished(store, &round.task_ref)?;
        }
    }
    store
        .get_campaign(campaign_ref)?
        .ok_or_else(|| "CAMPAIGN_NOT_FOUND".to_owned())
}

/// Reconcile all active (`RUNNING` / `WAITING_CRITIC`) campaigns on startup.
pub fn reconcile_active_campaigns(store: &Store) -> Result<usize> {
    let mut reconciled = 0usize;
    for state in [model::CAMPAIGN_RUNNING, model::CAMPAIGN_WAITING_CRITIC] {
        let active = store.list_campaigns(&crate::engine::store::CampaignFilter {
            state: Some(state.into()),
            workspace: None,
            limit: 64,
        })?;
        for cmp in active {
            let rounds = store.list_campaign_rounds(&cmp.campaign_ref)?;
            let has_stalled = rounds.iter().filter(|r| r.completed_at.is_none()).any(|r| {
                store.get_task(&r.task_ref).ok().flatten().is_some_and(|t| {
                    matches!(
                        t.state.as_str(),
                        model::TASK_COMPLETED | model::TASK_FAILED | model::TASK_CANCELLED
                    )
                })
            });
            if has_stalled {
                let _ = reconcile_campaign(store, &cmp.campaign_ref)?;
                reconciled += 1;
            }
        }
    }
    Ok(reconciled)
}

fn handle_researcher_finished(
    store: &Store,
    campaign: &CampaignRow,
    round: &CampaignRoundRow,
    task: &model::TaskRow,
) -> Result<()> {
    let result_text = task.result_text.as_deref().unwrap_or("");
    let decision = parse_decision(result_text);

    // Extract best observed metric for this task from passive experiments ledger
    // (or fallback to decision.metric_value).
    let task_exps = store
        .list_experiments(&crate::engine::store::ExperimentFilter {
            task_ref: Some(task.task_ref.clone()),
            limit: 50,
            ..Default::default()
        })
        .unwrap_or_default();

    let metric_key = campaign.primary_metric.as_deref().unwrap_or("net_bp");
    let mut observed_metric: Option<f64> = decision.as_ref().and_then(|d| d.metric_value);
    let mut observed_exp_ref: Option<String> = None;
    let mut any_gate_failed = false;
    let mut gate_notes: Vec<String> = Vec::new();

    for exp in &task_exps {
        if let Some(val) = experiments::extract_metric(exp.metrics_json.as_deref(), metric_key)
            && observed_metric.is_none_or(|cur| val > cur)
        {
            observed_metric = Some(val);
            observed_exp_ref = Some(exp.exp_ref.clone());
        }
        if let Some(report) = experiments::evaluate_gates(exp) {
            gate_notes.push(format!("{}: {}", exp.name, report.summary_line()));
            if report.failed > 0 {
                any_gate_failed = true;
            }
        }
    }

    let action_label = decision.as_ref().map(|d| d.action.as_str()).unwrap_or(
        if task.state == model::TASK_COMPLETED {
            "RUN_NEXT"
        } else {
            "TASK_FAILED"
        },
    );
    let decision_json = decision.as_ref().map(|d| d.raw_json.as_str());

    store.complete_campaign_round(
        &task.task_ref,
        Some(action_label),
        decision_json,
        observed_metric,
    )?;

    // Wait if parallel sibling arms in the same round are still active.
    let sibling_rounds = store.list_campaign_rounds(&campaign.campaign_ref)?;
    let same_round_siblings: Vec<&CampaignRoundRow> = sibling_rounds
        .iter()
        .filter(|r| r.round_num == round.round_num && r.role == model::CAMPAIGN_ROLE_RESEARCHER)
        .collect();
    if same_round_siblings.iter().any(|r| r.completed_at.is_none()) {
        return Ok(());
    }

    // Aggregate best metric across all arms of this round.
    let round_best_metric = same_round_siblings
        .iter()
        .filter_map(|r| r.metric_value)
        .fold(observed_metric, |acc, v| {
            Some(acc.map_or(v, |cur| cur.max(v)))
        });

    let (next_best_metric, next_best_exp, next_streak) =
        match (campaign.best_metric, round_best_metric) {
            (None, Some(v)) => (
                Some(v),
                observed_exp_ref.or_else(|| campaign.best_exp_ref.clone()),
                0,
            ),
            (Some(prev), Some(v)) if v > prev + 1e-9 => (
                Some(v),
                observed_exp_ref.or_else(|| campaign.best_exp_ref.clone()),
                0,
            ),
            (prev, _) => (
                prev,
                campaign.best_exp_ref.clone(),
                campaign.no_improve_streak + 1,
            ),
        };

    // 1. Explicit STOP_NOGO from Researcher.
    if let Some(dec) = decision.as_ref()
        && dec.action == DecisionAction::StopNoGo
    {
        let reason = dec
            .reason
            .clone()
            .unwrap_or_else(|| "AGENT_STOP_NOGO".into());
        store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_STOPPED_NOGO,
            campaign.current_round,
            campaign.current_stage,
            next_streak,
            next_best_metric,
            next_best_exp.as_deref(),
            None,
            campaign.critic_task_ref.as_deref(),
            decision_json,
            Some(&reason),
        )?;
        return Ok(());
    }

    // 2. If task itself failed/cancelled and no explicit continuation, stop cleanly.
    if task.state != model::TASK_COMPLETED {
        let reason = task
            .error_code
            .clone()
            .unwrap_or_else(|| format!("ROUND_TASK_{}", task.state));
        store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_FAILED,
            campaign.current_round,
            campaign.current_stage,
            next_streak,
            next_best_metric,
            next_best_exp.as_deref(),
            None,
            campaign.critic_task_ref.as_deref(),
            decision_json,
            Some(&reason),
        )?;
        return Ok(());
    }

    // 3. Hard circuit breaker: wall-clock budget.
    let elapsed_s = model::seconds_between(&campaign.created_at, &model::now()).unwrap_or(0);
    if campaign.max_wall_time_s > 0 && elapsed_s >= campaign.max_wall_time_s {
        store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_STOPPED_NOGO,
            campaign.current_round,
            campaign.current_stage,
            next_streak,
            next_best_metric,
            next_best_exp.as_deref(),
            None,
            campaign.critic_task_ref.as_deref(),
            decision_json,
            Some(&format!(
                "MAX_WALL_TIME_REACHED ({elapsed_s}s >= {}s)",
                campaign.max_wall_time_s
            )),
        )?;
        return Ok(());
    }

    let stages = load_funnel_stages(campaign);
    let max_stage = stages.iter().map(|s| s.stage).max().unwrap_or(1);

    // 4. Explicit PROMOTE request -> Staged Funnel check -> Independent Critic audit.
    if let Some(dec) = decision.as_ref()
        && dec.action == DecisionAction::Promote
    {
        // If not yet at final funnel stage and gates passed, advance stage first
        // instead of skipping OOS verification.
        if campaign.current_stage < max_stage && !any_gate_failed {
            let next_stage = campaign.current_stage + 1;
            if campaign.current_round < campaign.max_rounds {
                return enqueue_next_research_round(
                    store,
                    campaign,
                    task,
                    &stages,
                    campaign.current_round + 1,
                    next_stage,
                    next_streak,
                    next_best_metric,
                    next_best_exp.as_deref(),
                    decision.as_ref(),
                    None,
                    &gate_notes,
                    round.worktree_path.as_deref(),
                );
            }
        }
        // If gates failed on PROMOTE, bounce back to Researcher if budget permits.
        if any_gate_failed && campaign.current_round < campaign.max_rounds {
            let feedback = format!(
                "Promotion blocked by advisory gates in Stage {}:\n{}",
                campaign.current_stage,
                gate_notes.join("\n")
            );
            return enqueue_next_research_round(
                store,
                campaign,
                task,
                &stages,
                campaign.current_round + 1,
                campaign.current_stage,
                next_streak,
                next_best_metric,
                next_best_exp.as_deref(),
                decision.as_ref(),
                Some(&feedback),
                &gate_notes,
                round.worktree_path.as_deref(),
            );
        }
        // Final stage (or single stage) + gates clear -> spawn independent Critic!
        return spawn_critic_audit(
            store,
            campaign,
            round,
            task,
            next_streak,
            next_best_metric,
            next_best_exp.as_deref(),
            decision_json,
            &gate_notes,
        );
    }

    // 5. Hard circuit breaker: no-improve streak.
    if campaign.max_no_improve_streak > 0 && next_streak >= campaign.max_no_improve_streak {
        store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_STOPPED_NOGO,
            campaign.current_round,
            campaign.current_stage,
            next_streak,
            next_best_metric,
            next_best_exp.as_deref(),
            None,
            campaign.critic_task_ref.as_deref(),
            decision_json,
            Some(&format!(
                "NO_IMPROVE_STREAK_EXCEEDED ({next_streak}/{})",
                campaign.max_no_improve_streak
            )),
        )?;
        return Ok(());
    }

    // 6. Hard circuit breaker: max rounds reached.
    if campaign.current_round >= campaign.max_rounds {
        store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_STOPPED_NOGO,
            campaign.current_round,
            campaign.current_stage,
            next_streak,
            next_best_metric,
            next_best_exp.as_deref(),
            None,
            campaign.critic_task_ref.as_deref(),
            decision_json,
            Some(&format!(
                "MAX_ROUNDS_REACHED ({}/{})",
                campaign.current_round, campaign.max_rounds
            )),
        )?;
        return Ok(());
    }

    // 7. Determine next funnel stage (only advance if requested AND gates did not fail).
    let next_stage = if decision.as_ref().is_some_and(|d| d.advance_stage)
        && !any_gate_failed
        && campaign.current_stage < max_stage
    {
        campaign.current_stage + 1
    } else {
        campaign.current_stage
    };

    enqueue_next_research_round(
        store,
        campaign,
        task,
        &stages,
        campaign.current_round + 1,
        next_stage,
        next_streak,
        next_best_metric,
        next_best_exp.as_deref(),
        decision.as_ref(),
        None,
        &gate_notes,
        round.worktree_path.as_deref(),
    )
}

#[allow(clippy::too_many_arguments)]
fn enqueue_next_research_round(
    store: &Store,
    campaign: &CampaignRow,
    parent_task: &model::TaskRow,
    stages: &[FunnelStage],
    next_round: i64,
    next_stage: i64,
    next_streak: i64,
    best_metric: Option<f64>,
    best_exp_ref: Option<&str>,
    decision: Option<&CampaignDecision>,
    extra_feedback: Option<&str>,
    gate_notes: &[String],
    current_worktree: Option<&str>,
) -> Result<()> {
    let stage = stage_for(stages, next_stage);
    let decision_json = decision.map(|d| d.raw_json.as_str());

    // Parallel multi-arm exploration with isolated Git Worktrees.
    if let Some(dec) = decision
        && !dec.arms.is_empty()
    {
        let mut first_task_ref: Option<String> = None;
        for arm in &dec.arms {
            let slug = format!("r{next_round}-{}", arm.id);
            let alloc = create_worktree(
                Path::new(&campaign.workspace),
                &campaign.campaign_ref,
                &slug,
            )
            .ok();
            let arm_workspace = alloc
                .as_ref()
                .map(|a| a.path.to_string_lossy().into_owned())
                .unwrap_or_else(|| campaign.workspace.clone());
            let mut prompt_body = arm.prompt.clone();
            if let Some(h) = arm.hypothesis.as_deref() {
                prompt_body = format!("Arm hypothesis ({}): {h}\n\n{prompt_body}", arm.id);
            }
            let prompt = compose_researcher_prompt(
                campaign,
                next_round,
                stage,
                Some(&prompt_body),
                extra_feedback,
                (!gate_notes.is_empty()).then_some(gate_notes),
            );
            let task = store.submit(SubmitRequest {
                provider: campaign.provider.clone(),
                workspace: arm_workspace,
                prompt,
                title: Some(format!(
                    "[Campaign R{next_round}/S{next_stage} · {}] {}",
                    arm.id, campaign.title
                )),
                project: Some(campaign.project.clone()),
                model: campaign.model.clone(),
                parent_task_id: Some(parent_task.task_ref.clone()),
                execution_mode: Some(campaign.execution_mode.clone()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })?;
            if first_task_ref.is_none() {
                first_task_ref = Some(task.task_ref.clone());
            }
            store.record_campaign_round(&CampaignRoundCreate {
                campaign_ref: campaign.campaign_ref.clone(),
                round_num: next_round,
                stage: next_stage,
                role: model::CAMPAIGN_ROLE_RESEARCHER.into(),
                task_ref: task.task_ref,
                worktree_path: alloc
                    .as_ref()
                    .map(|a| a.path.to_string_lossy().into_owned()),
                git_branch: alloc.map(|a| a.branch),
            })?;
        }
        store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_RUNNING,
            next_round,
            next_stage,
            next_streak,
            best_metric,
            best_exp_ref,
            first_task_ref.as_deref(),
            campaign.critic_task_ref.as_deref(),
            decision_json,
            None,
        )?;
        return Ok(());
    }

    // Single-arm continuation; allocate an isolated worktree on MUTATE_CODE.
    let (target_workspace, wt_path, wt_branch) =
        if decision.is_some_and(|d| d.action == DecisionAction::MutateCode) {
            if let Some(existing) = current_worktree {
                (existing.to_owned(), Some(existing.to_owned()), None)
            } else if let Ok(alloc) = create_worktree(
                Path::new(&campaign.workspace),
                &campaign.campaign_ref,
                &format!("r{next_round}-mutate"),
            ) {
                let p = alloc.path.to_string_lossy().into_owned();
                (p.clone(), Some(p), Some(alloc.branch))
            } else {
                (campaign.workspace.clone(), None, None)
            }
        } else if let Some(existing) = current_worktree {
            (existing.to_owned(), Some(existing.to_owned()), None)
        } else {
            (campaign.workspace.clone(), None, None)
        };

    let next_hint = decision.and_then(|d| d.next_prompt.as_deref());
    let prompt = compose_researcher_prompt(
        campaign,
        next_round,
        stage,
        next_hint,
        extra_feedback,
        (!gate_notes.is_empty()).then_some(gate_notes),
    );
    let task = store.submit(SubmitRequest {
        provider: campaign.provider.clone(),
        workspace: target_workspace,
        prompt,
        title: Some(format!(
            "[Campaign R{next_round}/S{next_stage}] {}",
            campaign.title
        )),
        project: Some(campaign.project.clone()),
        model: campaign.model.clone(),
        parent_task_id: Some(parent_task.task_ref.clone()),
        execution_mode: Some(campaign.execution_mode.clone()),
        tmux_tag: None,
        continue_session: false,
        capsule_id: None,
        callback_chat: None,
    })?;
    store.record_campaign_round(&CampaignRoundCreate {
        campaign_ref: campaign.campaign_ref.clone(),
        round_num: next_round,
        stage: next_stage,
        role: model::CAMPAIGN_ROLE_RESEARCHER.into(),
        task_ref: task.task_ref.clone(),
        worktree_path: wt_path,
        git_branch: wt_branch,
    })?;
    store.update_campaign_progress(
        &campaign.campaign_ref,
        model::CAMPAIGN_RUNNING,
        next_round,
        next_stage,
        next_streak,
        best_metric,
        best_exp_ref,
        Some(&task.task_ref),
        campaign.critic_task_ref.as_deref(),
        decision_json,
        None,
    )?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn spawn_critic_audit(
    store: &Store,
    campaign: &CampaignRow,
    round: &CampaignRoundRow,
    researcher_task: &model::TaskRow,
    next_streak: i64,
    best_metric: Option<f64>,
    best_exp_ref: Option<&str>,
    decision_json: Option<&str>,
    gate_notes: &[String],
) -> Result<()> {
    let inspect_dir = round
        .worktree_path
        .as_deref()
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(&campaign.workspace));
    let diff = collect_git_diff(&inspect_dir);
    let critic_prompt = compose_critic_prompt(
        campaign,
        researcher_task,
        best_metric,
        best_exp_ref,
        gate_notes,
        &diff,
    );
    let critic_provider = campaign
        .critic_provider
        .clone()
        .unwrap_or_else(|| campaign.provider.clone());
    let critic_model = campaign
        .critic_model
        .clone()
        .or_else(|| campaign.model.clone());

    let critic_task = store.submit(SubmitRequest {
        provider: critic_provider,
        workspace: inspect_dir.to_string_lossy().into_owned(),
        prompt: critic_prompt,
        title: Some(format!(
            "[Critic Audit R{}] {}",
            campaign.current_round, campaign.title
        )),
        project: Some(campaign.project.clone()),
        model: critic_model,
        // Independent context: do NOT chain native session.
        parent_task_id: None,
        execution_mode: Some(campaign.execution_mode.clone()),
        tmux_tag: None,
        continue_session: false,
        capsule_id: None,
        callback_chat: None,
    })?;

    store.record_campaign_round(&CampaignRoundCreate {
        campaign_ref: campaign.campaign_ref.clone(),
        round_num: campaign.current_round,
        stage: campaign.current_stage,
        role: model::CAMPAIGN_ROLE_CRITIC.into(),
        task_ref: critic_task.task_ref.clone(),
        worktree_path: round.worktree_path.clone(),
        git_branch: round.git_branch.clone(),
    })?;
    store.update_campaign_progress(
        &campaign.campaign_ref,
        model::CAMPAIGN_WAITING_CRITIC,
        campaign.current_round,
        campaign.current_stage,
        next_streak,
        best_metric,
        best_exp_ref,
        Some(&critic_task.task_ref),
        Some(&critic_task.task_ref),
        decision_json,
        None,
    )?;
    Ok(())
}

fn handle_critic_finished(
    store: &Store,
    campaign: &CampaignRow,
    round: &CampaignRoundRow,
    critic_task: &model::TaskRow,
) -> Result<()> {
    let verdict = if critic_task.state == model::TASK_COMPLETED {
        parse_critic_verdict(critic_task.result_text.as_deref().unwrap_or(""))
    } else {
        CriticVerdict {
            passed: false,
            summary: format!("Critic task ended with state {}", critic_task.state),
            findings: vec!["CRITIC_EXECUTION_FAILED".into()],
            raw_json: json!({"verdict": "REJECT", "reason": "CRITIC_EXECUTION_FAILED"}).to_string(),
        }
    };
    let action_label = if verdict.passed {
        "CRITIC_PASS"
    } else {
        "CRITIC_REJECT"
    };
    store.complete_campaign_round(
        &critic_task.task_ref,
        Some(action_label),
        Some(&verdict.raw_json),
        None,
    )?;

    if verdict.passed {
        // Human approval breakpoint: pause in WAITING_APPROVAL for operator sign-off.
        store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_WAITING_APPROVAL,
            campaign.current_round,
            campaign.current_stage,
            campaign.no_improve_streak,
            campaign.best_metric,
            campaign.best_exp_ref.as_deref(),
            None,
            Some(&critic_task.task_ref),
            Some(&verdict.raw_json),
            Some(&verdict.summary),
        )?;
        return Ok(());
    }

    // Critic rejected: return to Researcher if budget remains, else STOP_NOGO.
    let elapsed_s = model::seconds_between(&campaign.created_at, &model::now()).unwrap_or(0);
    let over_wall = campaign.max_wall_time_s > 0 && elapsed_s >= campaign.max_wall_time_s;
    if campaign.current_round >= campaign.max_rounds || over_wall {
        store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_STOPPED_NOGO,
            campaign.current_round,
            campaign.current_stage,
            campaign.no_improve_streak + 1,
            campaign.best_metric,
            campaign.best_exp_ref.as_deref(),
            None,
            Some(&critic_task.task_ref),
            Some(&verdict.raw_json),
            Some(&format!(
                "CRITIC_REJECTED_BUDGET_EXHAUSTED: {}",
                verdict.summary
            )),
        )?;
        return Ok(());
    }

    let stages = load_funnel_stages(campaign);
    let feedback = format!(
        "Independent Critic REJECTED promotion.\nSummary: {}\nFindings:\n- {}",
        verdict.summary,
        if verdict.findings.is_empty() {
            "(no itemized findings)".into()
        } else {
            verdict.findings.join("\n- ")
        }
    );
    enqueue_next_research_round(
        store,
        campaign,
        critic_task,
        &stages,
        campaign.current_round + 1,
        campaign.current_stage,
        campaign.no_improve_streak + 1,
        campaign.best_metric,
        campaign.best_exp_ref.as_deref(),
        None,
        Some(&feedback),
        &[],
        round.worktree_path.as_deref(),
    )
}

// ---------------------------------------------------------------------------
// 5. Human Approval Breakpoint Actions
// ---------------------------------------------------------------------------

pub fn approve_campaign(
    store: &Store,
    campaign_ref: &str,
    note: Option<&str>,
) -> Result<CampaignRow> {
    let campaign = store
        .get_campaign(campaign_ref)?
        .ok_or_else(|| "CAMPAIGN_NOT_FOUND".to_owned())?;
    if campaign.state != model::CAMPAIGN_WAITING_APPROVAL {
        return Err(format!("CAMPAIGN_NOT_WAITING_APPROVAL:{}", campaign.state));
    }
    let reason = note
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| format!("HUMAN_APPROVED: {s}"))
        .unwrap_or_else(|| "HUMAN_APPROVED".into());
    store.update_campaign_progress(
        &campaign.campaign_ref,
        model::CAMPAIGN_PROMOTED,
        campaign.current_round,
        campaign.current_stage,
        campaign.no_improve_streak,
        campaign.best_metric,
        campaign.best_exp_ref.as_deref(),
        None,
        campaign.critic_task_ref.as_deref(),
        campaign.last_decision_json.as_deref(),
        Some(&reason),
    )
}

pub fn reject_campaign(
    store: &Store,
    campaign_ref: &str,
    note: Option<&str>,
    continue_research: bool,
) -> Result<CampaignRow> {
    let campaign = store
        .get_campaign(campaign_ref)?
        .ok_or_else(|| "CAMPAIGN_NOT_FOUND".to_owned())?;
    if campaign.state != model::CAMPAIGN_WAITING_APPROVAL {
        return Err(format!("CAMPAIGN_NOT_WAITING_APPROVAL:{}", campaign.state));
    }
    let reason = note
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("HUMAN_REJECTED");
    if !continue_research {
        return store.update_campaign_progress(
            &campaign.campaign_ref,
            model::CAMPAIGN_STOPPED_NOGO,
            campaign.current_round,
            campaign.current_stage,
            campaign.no_improve_streak,
            campaign.best_metric,
            campaign.best_exp_ref.as_deref(),
            None,
            campaign.critic_task_ref.as_deref(),
            campaign.last_decision_json.as_deref(),
            Some(&format!("HUMAN_REJECTED: {reason}")),
        );
    }
    let stages = load_funnel_stages(&campaign);
    let stage = stage_for(&stages, campaign.current_stage);
    let next_round = campaign.current_round + 1;
    let prompt = compose_researcher_prompt(
        &campaign,
        next_round,
        stage,
        None,
        Some(&format!("Human reviewer rejected promotion: {reason}")),
        None,
    );
    let task = store.submit(SubmitRequest {
        provider: campaign.provider.clone(),
        workspace: campaign.workspace.clone(),
        prompt,
        title: Some(format!(
            "[Campaign R{next_round}/S{}] {}",
            campaign.current_stage, campaign.title
        )),
        project: Some(campaign.project.clone()),
        model: campaign.model.clone(),
        parent_task_id: campaign.critic_task_ref.clone(),
        execution_mode: Some(campaign.execution_mode.clone()),
        tmux_tag: None,
        continue_session: false,
        capsule_id: None,
        callback_chat: None,
    })?;
    store.record_campaign_round(&CampaignRoundCreate {
        campaign_ref: campaign.campaign_ref.clone(),
        round_num: next_round,
        stage: campaign.current_stage,
        role: model::CAMPAIGN_ROLE_RESEARCHER.into(),
        task_ref: task.task_ref.clone(),
        worktree_path: None,
        git_branch: None,
    })?;
    store.update_campaign_progress(
        &campaign.campaign_ref,
        model::CAMPAIGN_RUNNING,
        next_round,
        campaign.current_stage,
        campaign.no_improve_streak,
        campaign.best_metric,
        campaign.best_exp_ref.as_deref(),
        Some(&task.task_ref),
        campaign.critic_task_ref.as_deref(),
        campaign.last_decision_json.as_deref(),
        None,
    )
}

pub fn cancel_campaign(
    store: &Store,
    campaign_ref: &str,
    cleanup_worktrees: bool,
) -> Result<CampaignRow> {
    let campaign = store
        .get_campaign(campaign_ref)?
        .ok_or_else(|| "CAMPAIGN_NOT_FOUND".to_owned())?;
    let rounds = store.list_campaign_rounds(&campaign.campaign_ref)?;
    for r in &rounds {
        if r.completed_at.is_none() {
            let _ = store.request_cancel(&r.task_ref);
        }
    }
    if cleanup_worktrees {
        let _ = cleanup_campaign_worktrees(Path::new(&campaign.workspace), &campaign.campaign_ref);
    }
    store.update_campaign_progress(
        &campaign.campaign_ref,
        model::CAMPAIGN_CANCELLED,
        campaign.current_round,
        campaign.current_stage,
        campaign.no_improve_streak,
        campaign.best_metric,
        campaign.best_exp_ref.as_deref(),
        None,
        campaign.critic_task_ref.as_deref(),
        campaign.last_decision_json.as_deref(),
        Some("CANCELLED_BY_OPERATOR"),
    )
}

// ---------------------------------------------------------------------------
// 6. Prompt Composers & Serialization Helpers
// ---------------------------------------------------------------------------

fn compose_researcher_prompt(
    campaign: &CampaignRow,
    round_num: i64,
    stage: Option<&FunnelStage>,
    next_hint: Option<&str>,
    feedback: Option<&str>,
    gate_notes: Option<&[String]>,
) -> String {
    let stage_desc = stage
        .map(|s| format!("Stage {} ({}): {}", s.stage, s.name, s.objective))
        .unwrap_or_else(|| format!("Stage {}", campaign.current_stage));
    let best_str = campaign
        .best_metric
        .map(|v| format!("{v:.4}"))
        .unwrap_or_else(|| "-".into());
    let mut out = format!(
        "[Loop Research Campaign: {}]\n\
         goal: {}\n\
         round: {}/{} | {} | no_improve_streak: {}/{} | best({}): {}\n",
        campaign.campaign_ref,
        campaign.goal,
        round_num,
        campaign.max_rounds,
        stage_desc,
        campaign.no_improve_streak,
        campaign.max_no_improve_streak,
        campaign.primary_metric.as_deref().unwrap_or("net_bp"),
        best_str,
    );
    if let Some(tag) = campaign.strategy_tag.as_deref() {
        out.push_str(&format!("strategy_tag: {tag}\n"));
    }
    if let Some(notes) = gate_notes
        && !notes.is_empty()
    {
        out.push_str("\n[Previous Round Gate Summary]\n");
        for line in notes {
            out.push_str("- ");
            out.push_str(line);
            out.push('\n');
        }
    }
    if let Some(fb) = feedback {
        out.push_str("\n[Feedback / Audit Notes]\n");
        out.push_str(fb);
        out.push('\n');
    }
    if let Some(hint) = next_hint {
        out.push_str("\n[Current Round Instruction]\n");
        out.push_str(hint);
        out.push('\n');
    }
    out.push_str(
        "\n[Required End-of-Round Decision Block]\n\
         At the end of your response, emit one fenced JSON block so the Loop Campaign controller can advance automatically:\n\
         ```loop-decision\n\
         {\n\
           \"action\": \"RUN_NEXT | MUTATE_CODE | PROMOTE | STOP_NOGO\",\n\
           \"advance_stage\": false,\n\
           \"metric_value\": 0.0,\n\
           \"hypothesis\": \"short next hypothesis\",\n\
           \"next_prompt\": \"concrete next experiment step (for RUN_NEXT/MUTATE_CODE)\",\n\
           \"reason\": \"short attribution (for PROMOTE/STOP_NOGO)\",\n\
           \"arms\": []\n\
         }\n\
         ```\n\
         Optional `arms`: `[{\"id\": \"arm-a\", \"hypothesis\": \"...\", \"prompt\": \"...\"}]` to launch isolated Git Worktree parallel arms.",
    );
    out
}

fn compose_critic_prompt(
    campaign: &CampaignRow,
    researcher_task: &model::TaskRow,
    best_metric: Option<f64>,
    best_exp_ref: Option<&str>,
    gate_notes: &[String],
    git_diff: &str,
) -> String {
    let summary = researcher_task
        .result_text
        .as_deref()
        .unwrap_or("(no researcher summary)");
    let truncated_summary: String = summary.chars().take(6000).collect();
    let gates = if gate_notes.is_empty() {
        "(no advisory gate notes)".into()
    } else {
        gate_notes.join("\n")
    };
    format!(
        "[Independent Read-Only Critic Audit — Campaign {}]\n\
         You are an independent skeptical reviewer. DO NOT modify any files or run destructive commands.\n\
         Audit the Researcher's PROMOTE candidate for:\n\
         1. Look-ahead bias, data leakage, or overfitting to in-sample windows.\n\
         2. Latency sensitivity (e.g. 2.5ms Stress B degradation, inflight exposure).\n\
         3. Consistency between backtest assumptions and live trading constraints.\n\
         4. Code diff cleanliness and unintended side effects.\n\n\
         Campaign goal: {}\n\
         Best metric ({}): {} (exp: {})\n\n\
         [Gate Report]\n{}\n\n\
         [Researcher Summary]\n{}\n\n\
         [Git Diff]\n{}\n\n\
         [Required Verdict Block]\n\
         Conclude with:\n\
         ```loop-critic\n\
         {{\n\
           \"verdict\": \"PASS | REJECT\",\n\
           \"summary\": \"one-line audit verdict\",\n\
           \"findings\": [\"concrete issue or verification point\"]\n\
         }}\n\
         ```",
        campaign.campaign_ref,
        campaign.goal,
        campaign.primary_metric.as_deref().unwrap_or("net_bp"),
        best_metric
            .map(|v| format!("{v:.4}"))
            .unwrap_or_else(|| "-".into()),
        best_exp_ref.unwrap_or("-"),
        gates,
        truncated_summary,
        git_diff
    )
}

pub fn campaign_json(row: &CampaignRow, rounds: &[CampaignRoundRow]) -> Value {
    json!({
        "campaign_ref": row.campaign_ref,
        "workspace": row.workspace,
        "project": row.project,
        "title": row.title,
        "goal": row.goal,
        "strategy_tag": row.strategy_tag,
        "provider": row.provider,
        "model": row.model,
        "critic_provider": row.critic_provider,
        "critic_model": row.critic_model,
        "execution_mode": row.execution_mode,
        "state": row.state,
        "current_round": row.current_round,
        "current_stage": row.current_stage,
        "max_rounds": row.max_rounds,
        "max_wall_time_s": row.max_wall_time_s,
        "max_no_improve_streak": row.max_no_improve_streak,
        "no_improve_streak": row.no_improve_streak,
        "primary_metric": row.primary_metric,
        "best_metric": row.best_metric,
        "best_exp_ref": row.best_exp_ref,
        "active_task_ref": row.active_task_ref,
        "critic_task_ref": row.critic_task_ref,
        "stop_reason": row.stop_reason,
        "created_at": row.created_at,
        "updated_at": row.updated_at,
        "completed_at": row.completed_at,
        "rounds": rounds.iter().map(|r| json!({
            "round_num": r.round_num,
            "stage": r.stage,
            "role": r.role,
            "task_ref": r.task_ref,
            "worktree_path": r.worktree_path,
            "git_branch": r.git_branch,
            "decision_action": r.decision_action,
            "metric_value": r.metric_value,
            "created_at": r.created_at,
            "completed_at": r.completed_at,
        })).collect::<Vec<_>>(),
    })
}

pub fn render_list_markdown(rows: &[CampaignRow]) -> String {
    if rows.is_empty() {
        return "No campaigns recorded.\n".into();
    }
    let mut out = String::from(
        "| campaign_ref | state | round | stage | best | title | stop_reason |\n\
         | --- | --- | --- | --- | --- | --- | --- |\n",
    );
    for row in rows {
        let best = row
            .best_metric
            .map(|v| format!("{v:.3}"))
            .unwrap_or_else(|| "-".into());
        out.push_str(&format!(
            "| {} | {} | {}/{} | S{} | {} | {} | {} |\n",
            row.campaign_ref,
            row.state,
            row.current_round,
            row.max_rounds,
            row.current_stage,
            best,
            row.title.replace('|', "/"),
            row.stop_reason.as_deref().unwrap_or("-").replace('|', "/"),
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::store::Finish;

    fn open_store(dir: &tempfile::TempDir) -> Store {
        Store::open(&dir.path().join("campaign.sqlite3")).unwrap()
    }

    fn init_git_repo(dir: &Path) {
        let run = |args: &[&str]| {
            let status = Command::new("git")
                .args(args)
                .current_dir(dir)
                .status()
                .expect("git must be installed");
            assert!(status.success(), "git {:?} failed", args);
        };
        run(&["init", "-q"]);
        run(&["config", "user.email", "test@pvxlabs.local"]);
        run(&["config", "user.name", "PVX Test"]);
        fs::write(dir.join("strategy.rs"), "pub fn edge() -> f64 { 1.0 }\n").unwrap();
        run(&["add", "strategy.rs"]);
        run(&["commit", "-q", "-m", "initial"]);
    }

    #[test]
    fn parses_researcher_decision_and_critic_verdict() {
        let researcher_out = r#"
Analysis complete.

```loop-decision
{
  "action": "MUTATE_CODE",
  "advance_stage": true,
  "metric_value": 4.25,
  "hypothesis": "tighten toxshield",
  "next_prompt": "test toxshield=2.0",
  "arms": [
    {"id": "arm-a", "hypothesis": "k=1.5", "prompt": "run k=1.5"},
    {"id": "arm-b", "hypothesis": "k=2.0", "prompt": "run k=2.0"}
  ]
}
```
"#;
        let dec = parse_decision(researcher_out).expect("decision parsed");
        assert_eq!(dec.action, DecisionAction::MutateCode);
        assert!(dec.advance_stage);
        assert_eq!(dec.metric_value, Some(4.25));
        assert_eq!(dec.arms.len(), 2);

        let critic_pass = "Looks solid.\n```loop-critic\n{\"verdict\":\"PASS\",\"summary\":\"OOS stable\",\"findings\":[\"clean diff\"]}\n```";
        let v = parse_critic_verdict(critic_pass);
        assert!(v.passed);
        assert_eq!(v.summary, "OOS stable");

        // Fail-closed when block is missing.
        let missing = parse_critic_verdict("I forgot to output JSON");
        assert!(!missing.passed);
    }

    #[test]
    fn campaign_staged_funnel_critic_and_human_approval_flow() {
        let dir = tempfile::tempdir().unwrap();
        let store = open_store(&dir);
        let (cmp, t1) = start_campaign(
            &store,
            CampaignCreate {
                workspace: dir.path().display().to_string(),
                title: Some("LeadMM ToxShield".into()),
                goal: "Improve 2.5ms boot_p05 without losing fills".into(),
                strategy_tag: Some("leadmm".into()),
                provider: "claude".into(),
                model: None,
                critic_provider: Some("agy".into()),
                critic_model: None,
                execution_mode: Some("stdio".into()),
                max_rounds: 6,
                max_wall_time_s: 3600,
                max_no_improve_streak: 3,
                funnel_stages_json: Some(
                    serde_json::to_string(&vec![
                        FunnelStage {
                            stage: 1,
                            name: "fast_screen".into(),
                            objective: "Quick check".into(),
                        },
                        FunnelStage {
                            stage: 2,
                            name: "oos_verify".into(),
                            objective: "Full OOS".into(),
                        },
                    ])
                    .unwrap(),
                ),
                primary_metric: Some("net_bp".into()),
            },
        )
        .unwrap();
        assert_eq!(cmp.state, model::CAMPAIGN_RUNNING);
        assert_eq!(cmp.current_round, 1);
        assert_eq!(cmp.current_stage, 1);

        // Round 1 finishes with PROMOTE in Stage 1 -> Staged Funnel automatically
        // advances to Stage 2 (OOS) before Critic!
        assert!(store.claim(&t1.task_ref, "exe_c1").unwrap());
        store
            .finish(
                &t1.task_ref,
                "exe_c1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        "```loop-decision\n{\"action\":\"PROMOTE\",\"metric_value\":3.8}\n```"
                            .into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let after_r1 = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(after_r1.state, model::CAMPAIGN_RUNNING);
        assert_eq!(after_r1.current_round, 2);
        assert_eq!(after_r1.current_stage, 2);
        assert_eq!(after_r1.best_metric, Some(3.8));
        let t2_ref = after_r1.active_task_ref.clone().unwrap();

        // Round 2 (Stage 2 final) finishes with PROMOTE -> spawns independent Critic (agy)!
        assert!(store.claim(&t2_ref, "exe_c2").unwrap());
        store
            .finish(
                &t2_ref,
                "exe_c2",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        "```loop-decision\n{\"action\":\"PROMOTE\",\"metric_value\":4.1}\n```"
                            .into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let after_r2 = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(after_r2.state, model::CAMPAIGN_WAITING_CRITIC);
        let critic_ref = after_r2.critic_task_ref.clone().unwrap();
        let critic_task = store.get_task(&critic_ref).unwrap().unwrap();
        assert_eq!(critic_task.provider, "agy");
        assert!(critic_task.parent_task_id.is_none());

        // Critic returns REJECT -> bounces back to Researcher Round 3 with findings!
        assert!(store.claim(&critic_ref, "exe_crit1").unwrap());
        store
            .finish(
                &critic_ref,
                "exe_crit1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        "```loop-critic\n{\"verdict\":\"REJECT\",\"summary\":\"Check 2.5ms tail\",\"findings\":[\"inflight_pct spike\"]}\n```".into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let after_rej = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(after_rej.state, model::CAMPAIGN_RUNNING);
        assert_eq!(after_rej.current_round, 3);
        let t3_ref = after_rej.active_task_ref.clone().unwrap();
        let t3 = store.get_task(&t3_ref).unwrap().unwrap();
        assert!(t3.prompt.contains("inflight_pct spike"));

        // Round 3 fixes issue and requests PROMOTE -> Critic 2 returns PASS -> WAITING_APPROVAL!
        assert!(store.claim(&t3_ref, "exe_c3").unwrap());
        store
            .finish(
                &t3_ref,
                "exe_c3",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        "```loop-decision\n{\"action\":\"PROMOTE\",\"metric_value\":4.35}\n```"
                            .into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let wait_c2 = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(wait_c2.state, model::CAMPAIGN_WAITING_CRITIC);
        let crit2_ref = wait_c2.critic_task_ref.clone().unwrap();
        assert!(store.claim(&crit2_ref, "exe_crit2").unwrap());
        store
            .finish(
                &crit2_ref,
                "exe_crit2",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        "```loop-critic\n{\"verdict\":\"PASS\",\"summary\":\"Verified clean\",\"findings\":[]}\n```".into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let waiting_human = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(waiting_human.state, model::CAMPAIGN_WAITING_APPROVAL);

        // Human approves -> PROMOTED!
        let promoted =
            approve_campaign(&store, &cmp.campaign_ref, Some("deploy to pulse-B")).unwrap();
        assert_eq!(promoted.state, model::CAMPAIGN_PROMOTED);
        assert!(
            promoted
                .stop_reason
                .as_deref()
                .unwrap_or("")
                .contains("HUMAN_APPROVED")
        );
    }

    #[test]
    fn no_improve_streak_hard_circuit_breaker_stops_campaign() {
        let dir = tempfile::tempdir().unwrap();
        let store = open_store(&dir);
        let (cmp, t1) = start_campaign(
            &store,
            CampaignCreate {
                workspace: dir.path().display().to_string(),
                title: Some("Breaker Test".into()),
                goal: "Test streak breaker".into(),
                strategy_tag: None,
                provider: "claude".into(),
                model: None,
                critic_provider: None,
                critic_model: None,
                execution_mode: Some("stdio".into()),
                max_rounds: 6,
                max_wall_time_s: 3600,
                max_no_improve_streak: 2,
                funnel_stages_json: None,
                primary_metric: Some("net_bp".into()),
            },
        )
        .unwrap();

        // Round 1 sets baseline best = 2.0 (streak = 0)
        assert!(store.claim(&t1.task_ref, "exe_b1").unwrap());
        store
            .finish(
                &t1.task_ref,
                "exe_b1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        "```loop-decision\n{\"action\":\"RUN_NEXT\",\"metric_value\":2.0}\n```"
                            .into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let r2 = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(r2.no_improve_streak, 0);
        let t2 = r2.active_task_ref.unwrap();

        // Round 2: worse metric 1.5 (streak = 1)
        assert!(store.claim(&t2, "exe_b2").unwrap());
        store
            .finish(
                &t2,
                "exe_b2",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        "```loop-decision\n{\"action\":\"RUN_NEXT\",\"metric_value\":1.5}\n```"
                            .into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let r3 = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(r3.no_improve_streak, 1);
        let t3 = r3.active_task_ref.unwrap();

        // Round 3: still worse 1.8 (streak = 2 >= max_no_improve_streak) -> STOPPED_NOGO
        assert!(store.claim(&t3, "exe_b3").unwrap());
        store
            .finish(
                &t3,
                "exe_b3",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        "```loop-decision\n{\"action\":\"RUN_NEXT\",\"metric_value\":1.8}\n```"
                            .into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let stopped = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(stopped.state, model::CAMPAIGN_STOPPED_NOGO);
        assert!(
            stopped
                .stop_reason
                .as_deref()
                .unwrap_or("")
                .contains("NO_IMPROVE_STREAK_EXCEEDED")
        );
    }

    #[test]
    fn parallel_arms_allocate_isolated_git_worktrees_and_cleanup() {
        let dir = tempfile::tempdir().unwrap();
        init_git_repo(dir.path());
        let store = open_store(&dir);
        let (cmp, t1) = start_campaign(
            &store,
            CampaignCreate {
                workspace: dir.path().display().to_string(),
                title: Some("Parallel Worktree Test".into()),
                goal: "Explore two code branches in parallel".into(),
                strategy_tag: Some("leadmm".into()),
                provider: "claude".into(),
                model: None,
                critic_provider: None,
                critic_model: None,
                execution_mode: Some("stdio".into()),
                max_rounds: 4,
                max_wall_time_s: 3600,
                max_no_improve_streak: 3,
                funnel_stages_json: None,
                primary_metric: Some("net_bp".into()),
            },
        )
        .unwrap();

        assert!(store.claim(&t1.task_ref, "exe_w1").unwrap());
        store
            .finish(
                &t1.task_ref,
                "exe_w1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some(
                        r#"```loop-decision
{
  "action": "MUTATE_CODE",
  "metric_value": 1.0,
  "arms": [
    {"id": "arm-alpha", "hypothesis": "tight spread", "prompt": "try alpha"},
    {"id": "arm-beta", "hypothesis": "wide spread", "prompt": "try beta"}
  ]
}
```"#
                            .into(),
                    ),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();

        let rounds = store.list_campaign_rounds(&cmp.campaign_ref).unwrap();
        let r2_arms: Vec<&CampaignRoundRow> = rounds.iter().filter(|r| r.round_num == 2).collect();
        assert_eq!(r2_arms.len(), 2);
        let wt0 = r2_arms[0].worktree_path.as_deref().unwrap();
        let wt1 = r2_arms[1].worktree_path.as_deref().unwrap();
        assert_ne!(wt0, wt1);
        assert!(Path::new(wt0).join("strategy.rs").exists());
        assert!(Path::new(wt1).join("strategy.rs").exists());

        // Distinct workspaces mean scheduler's workspace exclusion lets both run concurrently.
        let t_a = store.get_task(&r2_arms[0].task_ref).unwrap().unwrap();
        let t_b = store.get_task(&r2_arms[1].task_ref).unwrap().unwrap();
        assert_ne!(t_a.workspace, t_b.workspace);

        // Clean up worktrees on cancel.
        let cancelled = cancel_campaign(&store, &cmp.campaign_ref, true).unwrap();
        assert_eq!(cancelled.state, model::CAMPAIGN_CANCELLED);
        assert!(!Path::new(wt0).exists());
        assert!(!Path::new(wt1).exists());
    }

    #[test]
    fn manual_tmux_completion_advances_campaign_idempotently() {
        let dir = tempfile::tempdir().unwrap();
        let store = open_store(&dir);
        let ws = dir.path().join("repo");
        std::fs::create_dir_all(&ws).unwrap();

        let (cmp, t1) = start_campaign(
            &store,
            CampaignCreate {
                workspace: ws.display().to_string(),
                title: Some("outer-loop-race".into()),
                goal: "verify manual tmux completion hook".into(),
                strategy_tag: Some("toxshield".into()),
                provider: "agy".into(),
                model: None,
                critic_provider: None,
                critic_model: None,
                execution_mode: Some("tmux".into()),
                max_rounds: 4,
                max_wall_time_s: 3600,
                max_no_improve_streak: 2,
                funnel_stages_json: None,
                primary_metric: Some("mean_oos_net_usd".into()),
            },
        )
        .unwrap();

        assert!(store.claim(&t1.task_ref, "exe_r1").unwrap());
        assert!(store.set_waiting_jobs(&t1.task_ref, "exe_r1").unwrap());
        store
            .set_manual_tmux_state(
                &t1.task_ref,
                false,
                Some(
                    r#"Round 1 summary
```loop-decision
{"action":"RUN_NEXT","metric_value":0.1778,"next_prompt":"run round 2"}
```"#,
                ),
            )
            .unwrap();

        let after = store.get_campaign(&cmp.campaign_ref).unwrap().unwrap();
        assert_eq!(after.current_round, 2);
        assert_eq!(after.best_metric, Some(0.1778));
        let rounds = store.list_campaign_rounds(&cmp.campaign_ref).unwrap();
        assert_eq!(rounds.len(), 2);

        // Calling reconcile_campaign or on_task_finished again must be a strict no-op.
        on_task_finished(&store, &t1.task_ref).unwrap();
        let reconciled = reconcile_campaign(&store, &cmp.campaign_ref).unwrap();
        assert_eq!(reconciled.current_round, 2);
        assert_eq!(
            store.list_campaign_rounds(&cmp.campaign_ref).unwrap().len(),
            2
        );
    }
}
