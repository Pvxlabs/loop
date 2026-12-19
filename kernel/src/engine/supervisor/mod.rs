//! Lightweight two-tier Supervisor Harness for Loop.app.
//!
//! - **Tier 1 (System 1)**: TypeSafe AI Jev (`jev-latest`) performs parallel
//!   calibrated judgments (`noul`, `choice`, `score`) in ~200–350ms to decide
//!   whether an event can be auto-approved, needs System 2 investigation, or
//!   must be escalated to a human.
//! - **Tier 2 (System 2)**: OpenCode Go DeepSeek (`deepseek-v4.1-flash`) runs a
//!   bounded ReAct loop equipped with local `ShellExecManager` tools (and later
//!   P620 remote task tools) to inspect state, run lightweight local checks,
//!   and produce grounded decisions.

pub mod http_client;
pub mod jev;
pub mod opencode_go;
pub mod router;
pub mod usage;

use crate::engine::Result;
use crate::engine::shell_exec::{ExecRequest, Manager as ShellExecManager};
use jev::{JevClient, TriageAction, WaitingInputTriage};
use opencode_go::{ChatMessage, OpenCodeGoClient, ToolDef};
use router::{EscalationDecision, EscalationRequest, RouteDecision, RouteRequest};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;

const DEFAULT_MAX_STEPS: usize = 8;

#[derive(Clone, Debug)]
pub struct SupervisorConfig {
    pub typesafe_api_key: Option<String>,
    pub opencode_go_api_key: Option<String>,
    pub jev_model: String,
    pub opencode_model: String,
    pub jev_monthly_budget: u64,
    pub max_steps: usize,
}

impl SupervisorConfig {
    /// Load API keys from environment variables first, falling back to
    /// `~/.config/loop/supervisor.env` (`KEY=VALUE` lines).
    pub fn load() -> Self {
        let mut file_vars = BTreeMap::new();
        if let Some(path) = default_env_file()
            && let Ok(raw) = std::fs::read_to_string(path)
        {
            for line in raw.lines() {
                let trimmed = line.trim();
                if trimmed.is_empty() || trimmed.starts_with('#') {
                    continue;
                }
                if let Some((k, v)) = trimmed.split_once('=') {
                    let key = k.trim().to_owned();
                    let val = v.trim().trim_matches('"').trim_matches('\'').to_owned();
                    if !val.is_empty() {
                        file_vars.insert(key, val);
                    }
                }
            }
        }

        let pick = |name: &str| -> Option<String> {
            std::env::var(name)
                .ok()
                .filter(|v| !v.trim().is_empty())
                .or_else(|| file_vars.get(name).cloned())
        };

        let jev_monthly_budget = pick("LOOP_JEV_MONTHLY_BUDGET")
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|&v| v > 0)
            .unwrap_or(usage::DEFAULT_JEV_MONTHLY_BUDGET);
        Self {
            typesafe_api_key: pick("TYPESAFE_API_KEY"),
            opencode_go_api_key: pick("OPENCODE_GO_API_KEY"),
            jev_model: pick("LOOP_JEV_MODEL").unwrap_or_else(|| jev::DEFAULT_JEV_MODEL.to_owned()),
            opencode_model: pick("LOOP_OPENCODE_MODEL")
                .unwrap_or_else(|| opencode_go::DEFAULT_OPENCODE_MODEL.to_owned()),
            jev_monthly_budget,
            max_steps: DEFAULT_MAX_STEPS,
        }
    }
}

fn default_env_file() -> Option<PathBuf> {
    std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config/loop/supervisor.env"))
}

#[derive(Clone, Debug, Serialize)]
pub struct ToolTrace {
    pub step: usize,
    pub tool_name: String,
    pub arguments: Value,
    pub output_preview: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct AgentRunResult {
    pub session_id: String,
    pub steps: usize,
    pub final_answer: String,
    pub traces: Vec<ToolTrace>,
}

#[derive(Clone, Debug, Serialize)]
pub struct SupervisionOutcome {
    pub triage: WaitingInputTriage,
    pub system2: Option<AgentRunResult>,
}

pub struct SupervisorHarness {
    config: SupervisorConfig,
    jev: Option<JevClient>,
    deepseek: Option<OpenCodeGoClient>,
    shell: Arc<ShellExecManager>,
    max_steps: usize,
}

impl SupervisorHarness {
    pub fn from_config(config: SupervisorConfig, shell: Arc<ShellExecManager>) -> Self {
        let jev = config
            .typesafe_api_key
            .clone()
            .map(|k| JevClient::new(k).with_model(config.jev_model.clone()));
        let deepseek = config
            .opencode_go_api_key
            .clone()
            .map(|k| OpenCodeGoClient::new(k).with_model(config.opencode_model.clone()));
        let max_steps = config.max_steps;
        Self {
            config,
            jev,
            deepseek,
            shell,
            max_steps,
        }
    }

    pub fn usage_report(&self) -> Value {
        usage::fetch_usage_snapshot(&self.config)
    }

    pub fn triage_waiting_input(&self, state: Value) -> Result<WaitingInputTriage> {
        let jev = self
            .jev
            .as_ref()
            .ok_or_else(|| "SUPERVISOR_MISSING_TYPESAFE_API_KEY".to_string())?;
        jev.triage_waiting_input(state)
    }

    /// Route an incoming task to the optimal `(provider, model, effort)` tier
    /// (`L0` Pi DeepSeek Flash -> `L1` AGY Helium -> `L2-Eng` Pi DeepSeek Flash / `L2-Research` AGY Neon -> `L3` AGY Carbon / Orchestrator).
    /// Uses System 1 (JEV) when configured and falls back cleanly to deterministic heuristics.
    pub fn route_task(&self, mut request: RouteRequest) -> RouteDecision {
        if request.opencode_rolling_remaining_pct.is_none()
            && self.config.opencode_go_api_key.is_some()
        {
            let snapshot = usage::fetch_usage_snapshot(&self.config);
            if let Some(used) = snapshot
                .pointer("/opencode_go/live/rolling/percent")
                .and_then(Value::as_f64)
            {
                request.opencode_rolling_remaining_pct = Some((100.0 - used).clamp(0.0, 100.0));
            }
        }
        if let Some(jev) = self.jev.as_ref()
            && let Ok(decision) = router::route_with_jev(jev, &request)
        {
            return decision;
        }
        router::route_heuristic(&request)
    }

    pub fn escalate_task(&self, request: &EscalationRequest) -> EscalationDecision {
        router::compute_escalation(request)
    }

    /// Run DeepSeek System 2 in a bounded ReAct loop with local `local_shell` tool.
    pub fn run_local_task(
        &self,
        session_id: &str,
        prompt: &str,
        cwd: &str,
    ) -> Result<AgentRunResult> {
        let deepseek = self
            .deepseek
            .as_ref()
            .ok_or_else(|| "SUPERVISOR_MISSING_OPENCODE_GO_API_KEY".to_string())?;

        let tools = vec![ToolDef::function(
            "local_shell",
            "Execute a local shell command on iMac inside an isolated process group with secret redaction and destructive guardrails.",
            json!({
                "type": "object",
                "properties": {
                    "command": {
                        "type": "string",
                        "description": "Shell command to run via /bin/sh -c"
                    },
                    "cwd": {
                        "type": "string",
                        "description": "Optional working directory (defaults to task cwd)"
                    },
                    "timeout_ms": {
                        "type": "integer",
                        "description": "Optional timeout in ms (default 15000)"
                    }
                },
                "required": ["command"]
            }),
        )];

        let system_prompt = format!(
            "You are Loop Supervisor running natively on the user's iMac. \
             Default working directory: {cwd}. \
             Use `local_shell` for lightweight local checks, git inspection, or verification. \
             Be concise, factual, and never fabricate command output."
        );

        let mut messages = vec![
            ChatMessage::system(system_prompt),
            ChatMessage::user(prompt),
        ];
        let mut traces = Vec::new();

        for step in 1..=self.max_steps {
            let completion = deepseek.chat(session_id, &messages, &tools, Some(1024))?;
            if completion.tool_calls.is_empty() {
                return Ok(AgentRunResult {
                    session_id: session_id.to_owned(),
                    steps: step,
                    final_answer: completion.content.unwrap_or_default(),
                    traces,
                });
            }

            messages.push(ChatMessage::assistant(
                completion.content.clone(),
                Some(completion.tool_calls.clone()),
            ));

            for call in &completion.tool_calls {
                let args: Value =
                    serde_json::from_str(&call.function.arguments).unwrap_or_else(|_| json!({}));
                let result_text = match call.function.name.as_str() {
                    "local_shell" => self.exec_local_shell(&args, cwd),
                    other => json!({"error": format!("UNKNOWN_TOOL:{other}")}).to_string(),
                };
                traces.push(ToolTrace {
                    step,
                    tool_name: call.function.name.clone(),
                    arguments: args,
                    output_preview: result_text.chars().take(400).collect(),
                });
                messages.push(ChatMessage::tool_result(call.id.clone(), result_text));
            }
        }

        Err(format!("SUPERVISOR_MAX_STEPS_EXCEEDED:{}", self.max_steps))
    }

    /// Full System 1 -> System 2 supervision pipeline for a `WAITING_INPUT` event.
    pub fn supervise_waiting_input(
        &self,
        session_id: &str,
        waiting_state: Value,
        cwd: &str,
    ) -> Result<SupervisionOutcome> {
        let triage = self.triage_waiting_input(waiting_state.clone())?;
        let system2 = match triage.action {
            TriageAction::EscalateDeepSeek => {
                let prompt = format!(
                    "A P620 coding task is parked at WAITING_INPUT.\n\
                     System 1 (Jev) escalated this for your analysis ({reason}).\n\
                     Waiting state:\n{waiting_state}\n\n\
                     Inspect local repo/context if helpful, then recommend either:\n\
                     1) exact safe input to send to P620, or\n\
                     2) escalate to human with a 1-sentence reason.",
                    reason = triage.reason
                );
                Some(self.run_local_task(session_id, &prompt, cwd)?)
            }
            TriageAction::AutoApprove | TriageAction::EscalateHuman => None,
        };
        Ok(SupervisionOutcome { triage, system2 })
    }

    fn exec_local_shell(&self, args: &Value, default_cwd: &str) -> String {
        let command = args
            .get("command")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        let cwd = args
            .get("cwd")
            .and_then(Value::as_str)
            .unwrap_or(default_cwd)
            .to_owned();
        let timeout_ms = args
            .get("timeout_ms")
            .and_then(Value::as_u64)
            .unwrap_or(15_000);
        match self.shell.exec(ExecRequest {
            command,
            cwd: Some(cwd),
            timeout_ms,
            background: false,
            env: BTreeMap::new(),
        }) {
            Ok(val) => val.to_string(),
            Err(err) => json!({"error": err}).to_string(),
        }
    }
}
