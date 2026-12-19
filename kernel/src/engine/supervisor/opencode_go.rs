//! OpenCode Go (DeepSeek) System 2 reasoning & tool-calling client.
//!
//! Uses `https://opencode.ai/zen/go/v1/chat/completions` with required
//! `User-Agent` and stable `x-opencode-session` headers, plus automatic retry
//! on transient 403 ("Endpoint is unavailable") / 429 / 5xx responses.

use super::http_client::post_json;
use crate::engine::Result;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::time::Duration;

pub const DEFAULT_OPENCODE_ENDPOINT: &str = "https://opencode.ai/zen/go/v1/chat/completions";
pub const DEFAULT_OPENCODE_MODEL: &str = "deepseek-v4.1-flash";
pub const DEFAULT_USER_AGENT: &str = "loop-supervisor/0.1";

#[derive(Clone, Debug)]
pub struct OpenCodeGoClient {
    api_key: String,
    endpoint: String,
    model: String,
    user_agent: String,
    timeout_secs: u64,
    max_retries: usize,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ChatMessage {
    pub role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_calls: Option<Vec<ToolCall>>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ToolCall {
    pub id: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub function: ToolCallFunction,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ToolCallFunction {
    pub name: String,
    pub arguments: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct ToolDef {
    #[serde(rename = "type")]
    pub kind: String,
    pub function: ToolFunctionDef,
}

#[derive(Clone, Debug, Serialize)]
pub struct ToolFunctionDef {
    pub name: String,
    pub description: String,
    pub parameters: Value,
}

#[derive(Clone, Debug)]
pub struct ChatCompletion {
    pub id: String,
    pub model: String,
    pub finish_reason: String,
    pub content: Option<String>,
    pub reasoning_content: Option<String>,
    pub tool_calls: Vec<ToolCall>,
    pub usage: Value,
    pub elapsed_ms: u64,
}

impl ChatMessage {
    pub fn system(text: impl Into<String>) -> Self {
        Self {
            role: "system".into(),
            content: Some(text.into()),
            tool_call_id: None,
            tool_calls: None,
        }
    }

    pub fn user(text: impl Into<String>) -> Self {
        Self {
            role: "user".into(),
            content: Some(text.into()),
            tool_call_id: None,
            tool_calls: None,
        }
    }

    pub fn assistant(content: Option<String>, tool_calls: Option<Vec<ToolCall>>) -> Self {
        Self {
            role: "assistant".into(),
            content,
            tool_call_id: None,
            tool_calls,
        }
    }

    pub fn tool_result(tool_call_id: impl Into<String>, content: impl Into<String>) -> Self {
        Self {
            role: "tool".into(),
            content: Some(content.into()),
            tool_call_id: Some(tool_call_id.into()),
            tool_calls: None,
        }
    }
}

impl ToolDef {
    pub fn function(
        name: impl Into<String>,
        description: impl Into<String>,
        parameters: Value,
    ) -> Self {
        Self {
            kind: "function".into(),
            function: ToolFunctionDef {
                name: name.into(),
                description: description.into(),
                parameters,
            },
        }
    }
}

impl OpenCodeGoClient {
    pub fn new(api_key: String) -> Self {
        Self {
            api_key,
            endpoint: DEFAULT_OPENCODE_ENDPOINT.to_owned(),
            model: DEFAULT_OPENCODE_MODEL.to_owned(),
            user_agent: DEFAULT_USER_AGENT.to_owned(),
            timeout_secs: 60,
            max_retries: 3,
        }
    }

    pub fn with_endpoint(mut self, endpoint: String) -> Self {
        self.endpoint = endpoint;
        self
    }

    pub fn with_model(mut self, model: String) -> Self {
        self.model = model;
        self
    }

    pub fn with_timeout_secs(mut self, timeout_secs: u64) -> Self {
        self.timeout_secs = timeout_secs.max(1);
        self
    }

    pub fn with_max_retries(mut self, max_retries: usize) -> Self {
        self.max_retries = max_retries.max(1);
        self
    }

    pub fn chat(
        &self,
        session_id: &str,
        messages: &[ChatMessage],
        tools: &[ToolDef],
        max_tokens: Option<u32>,
    ) -> Result<ChatCompletion> {
        let mut payload = json!({
            "model": self.model,
            "messages": messages,
        });
        if !tools.is_empty() {
            payload["tools"] =
                serde_json::to_value(tools).map_err(|e| format!("OPENCODE_TOOLS_ENCODE:{e}"))?;
        }
        if let Some(limit) = max_tokens {
            payload["max_tokens"] = json!(limit);
        }

        let auth = format!("Bearer {}", self.api_key);
        let headers = [
            ("Authorization", auth.as_str()),
            ("User-Agent", self.user_agent.as_str()),
            ("x-opencode-session", session_id),
        ];

        let mut last_err = String::new();
        for attempt in 0..self.max_retries {
            match post_json(&self.endpoint, &headers, &payload, self.timeout_secs) {
                Ok(resp) if resp.status >= 200 && resp.status < 300 => {
                    let parsed = parse_completion(&resp.body, resp.elapsed_ms)?;
                    super::usage::record_opencode(&parsed.usage);
                    return Ok(parsed);
                }
                Ok(resp) => {
                    let transient = is_transient_error(resp.status, &resp.body);
                    let preview: String = resp.body.chars().take(240).collect();
                    last_err = format!("OPENCODE_HTTP_{}:{}", resp.status, preview);
                    if !transient || attempt + 1 == self.max_retries {
                        return Err(last_err);
                    }
                }
                Err(err) => {
                    last_err = err;
                    if attempt + 1 == self.max_retries {
                        return Err(last_err);
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(400 * (1u64 << attempt)));
        }

        Err(last_err)
    }
}

fn is_transient_error(status: u16, body: &str) -> bool {
    if status == 429 || status >= 500 {
        return true;
    }
    status == 403 && body.contains("Endpoint is unavailable")
}

fn parse_completion(raw: &str, elapsed_ms: u64) -> Result<ChatCompletion> {
    let v: Value = serde_json::from_str(raw).map_err(|e| format!("OPENCODE_DECODE:{e}"))?;
    let choice = v
        .get("choices")
        .and_then(Value::as_array)
        .and_then(|arr| arr.first())
        .ok_or_else(|| "OPENCODE_EMPTY_CHOICES".to_string())?;
    let msg = choice
        .get("message")
        .ok_or_else(|| "OPENCODE_MISSING_MESSAGE".to_string())?;

    let content = msg
        .get("content")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let reasoning_content = msg
        .get("reasoning_content")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let tool_calls: Vec<ToolCall> = msg
        .get("tool_calls")
        .cloned()
        .map(serde_json::from_value)
        .transpose()
        .map_err(|e| format!("OPENCODE_TOOL_CALLS_DECODE:{e}"))?
        .unwrap_or_default();

    Ok(ChatCompletion {
        id: v.get("id").and_then(Value::as_str).unwrap_or("").to_owned(),
        model: v
            .get("model")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned(),
        finish_reason: choice
            .get("finish_reason")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned(),
        content,
        reasoning_content,
        tool_calls,
        usage: v.get("usage").cloned().unwrap_or(Value::Null),
        elapsed_ms,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transient_error_detection_handles_opencode_403_outage() {
        assert!(is_transient_error(
            403,
            r#"{"error":"Upstream request failed: Endpoint is unavailable."}"#
        ));
        assert!(!is_transient_error(403, r#"{"error":"Invalid API key"}"#));
        assert!(is_transient_error(429, "rate limited"));
        assert!(is_transient_error(503, "unavailable"));
    }

    #[test]
    fn parses_tool_call_completion_payload() {
        let sample = r#"{
            "id": "gw-123",
            "model": "deepseek-v4.1-flash",
            "choices": [{
                "finish_reason": "tool_calls",
                "message": {
                    "role": "assistant",
                    "content": null,
                    "reasoning_content": "check git",
                    "tool_calls": [{
                        "id": "call_1",
                        "type": "function",
                        "function": {"name": "local_shell", "arguments": "{\"command\":\"git status\"}"}
                    }]
                }
            }],
            "usage": {"total_tokens": 100}
        }"#;
        let parsed = parse_completion(sample, 1200).unwrap();
        assert_eq!(parsed.finish_reason, "tool_calls");
        assert_eq!(parsed.tool_calls.len(), 1);
        assert_eq!(parsed.tool_calls[0].function.name, "local_shell");
    }
}
