//! Pure payload classification helpers for `host_ring`.

use romacs_agent_log::wire;
use serde_json::Value as Json;

pub(super) use romacs_agent_log::wire::{
    claude_block_ids, is_agy_prompt_reply, is_input_turn_start, rpc_id_prefix,
};

/// Parse output at most once. Mid-turn settings are retained for reattach
/// even when no lifecycle event needs to be interpreted.
pub(super) fn output(text: &str, idle: bool) -> (Option<Json>, [bool; 2]) {
    let mut mode = text.contains("\"sessionUpdate\":\"current_mode_update\"");
    let options = !mode && (text.contains("\"sessionUpdate\":\"config_option_update\"")
        || text.contains("\"id\":\"session/set_config_option:"));
    let event = out_needs_parse(text, idle);
    let payload = (options || event).then(|| parse_field(text, "out")).flatten();
    let mut other = false;
    if options && let Some(out) = &payload {
        let config = out.pointer("/params/update/configOptions")
            .or_else(|| out.pointer("/result/configOptions"))
            .and_then(Json::as_array);
        for id in config.into_iter().flatten().filter_map(|option| option.get("id")?.as_str()) {
            if id == "mode" { mode = true } else { other = true }
        }
    }
    (if event { payload } else { None }, [mode, other])
}

pub(super) fn parse_field(text: &str, field: &str) -> Option<Json> {
    let mut doc: Json = serde_json::from_str(text).ok()?;
    doc.as_object_mut()?.remove(field)
}

fn out_needs_parse(text: &str, idle: bool) -> bool {
    if idle {
        return true;
    }
    text.contains("\"result\"")
        || text.contains("\"error\"")
        || text.contains("\"rate_limit_event\"")
        || text.contains("\"control_request\"")
        || text.contains("\"control_cancel_request\"")
        || text.contains("requestApproval\"")
        || text.contains("\"mcpServer/elicitation/request\"")
        || text.contains("requestUserInput\"")
        || text.contains("request_permission\"")
        || text.contains("\"serverRequest/resolved\"")
        || text.contains("\"turn/completed\"")
        || text.contains("\"turn/started\"")
        || text.contains("\"item/completed\"")
        || text.contains("\"turn.completed\"")
        || text.contains("\"turn.failed\"")
        || text.contains("\"stopReason\"")
        || text.contains("\"system\"")
        || text.contains("\"assistant\"")
        || text.contains("\"user\"")
        || text.contains("\"message_start\"")
}

pub(super) fn is_claude_turn_start(harness: &str, kind: Option<&str>, payload: &Json, saw_init: bool) -> bool {
    if harness != "claude" {
        return false;
    }
    match kind {
        Some("assistant" | "user" | "stream_event") => true,
        Some("system") => match payload.get("subtype").and_then(Json::as_str) {
            Some("init") => saw_init,
            Some("status") => payload.get("status").and_then(Json::as_str) == Some("requesting"),
            _ => false,
        },
        _ => false,
    }
}

pub(super) fn is_claude_task_event(kind: Option<&str>, payload: &Json) -> bool {
    kind == Some("system")
        && matches!(
            payload.get("subtype").and_then(Json::as_str),
            Some("task_started" | "task_updated" | "task_notification")
        )
}

pub(super) fn is_codex_plan_offer(method: Option<&str>, payload: &Json) -> bool {
    method == Some("item/completed")
        && payload.pointer("/params/item/type").and_then(Json::as_str) == Some("plan")
        && payload.pointer("/params/item/text").and_then(Json::as_str).is_some()
}

pub(super) fn is_turn_end(kind: Option<&str>, method: Option<&str>, payload: &Json, in_turn: bool) -> bool {
    wire::is_unconditional_turn_end(kind, method)
        || (in_turn && (wire::is_agy_prompt_reply(payload) || wire::is_turn_start_error(payload)))
}

/// Claude repeats init on later turns. Only its first init belongs in
/// the handshake. Replies from all harnesses count while idle.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Handshake {
    FirstInit,
    LaterInit,
    Reply,
    Other,
}

pub(super) fn handshake_out(
    kind: Option<&str>,
    method: Option<&str>,
    payload: &Json,
    idle: bool,
    saw_init: bool,
) -> Handshake {
    if kind == Some("system") && payload.get("subtype").and_then(Json::as_str) == Some("init") {
        return if saw_init { Handshake::LaterInit } else { Handshake::FirstInit };
    }
    if !idle {
        return Handshake::Other;
    }
    let reply = matches!(kind, Some("control_response" | "thread.started"))
        || (method.is_none() && payload.get("result").is_some()
            && payload.get("id").is_some() && !rpc_id_prefix(payload, "initialize:")
            && !rpc_id_prefix(payload, "turn/steer:"));
    if reply { Handshake::Reply } else { Handshake::Other }
}

pub(super) fn is_handshake_error(payload: &Json) -> bool {
    payload.get("error").is_some()
        && ["initialize:", "thread/start:", "thread/resume:", "thread/fork:", "session/new:", "session/resume:"]
            .iter()
            .any(|p| rpc_id_prefix(payload, p))
}

pub(super) fn handshake_model(payload: &Json) -> Option<String> {
    payload
        .get("model")
        .or_else(|| payload.pointer("/result/model"))
        .and_then(Json::as_str)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

pub(super) fn resolved_ask_id(method: Option<&str>, payload: &Json) -> Option<String> {
    if payload.get("type").and_then(Json::as_str) == Some("control_cancel_request") {
        return payload.get("request_id").and_then(json_id_str);
    }
    (method == Some("serverRequest/resolved"))
        .then(|| payload.pointer("/params/requestId").and_then(json_id_str))
        .flatten()
}

pub(super) fn needs_attention(payload: &Json) -> bool {
    !matches!(payload.pointer("/request/subtype").and_then(Json::as_str), Some("hook_callback" | "elicitation"))
}

pub(super) fn ask_id(kind: Option<&str>, payload: &Json) -> Option<String> {
    if kind == Some("control_request") {
        return payload.get("request_id").and_then(Json::as_str).map(ToOwned::to_owned);
    }
    if let Some(method) = payload.get("method").and_then(Json::as_str)
        && (method.contains("requestApproval")
            || method == "mcpServer/elicitation/request"
            || method.contains("requestUserInput")
            || method.contains("request_permission"))
    {
        return payload.get("id").and_then(json_id_str);
    }
    None
}

pub(super) fn answer_id(payload: &Json) -> Option<String> {
    if payload.get("type").and_then(Json::as_str) == Some("control_response") {
        return payload.pointer("/response/request_id").and_then(Json::as_str).map(ToOwned::to_owned);
    }
    if payload.get("result").is_some() || payload.get("error").is_some() {
        return payload.get("id").and_then(json_id_str);
    }
    None
}

fn json_id_str(val: &Json) -> Option<String> {
    match val {
        Json::String(s) => Some(s.clone()),
        Json::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

pub(super) fn rpc_error_message(val: &Json) -> Option<String> {
    if let Some(s) = val.as_str().filter(|s| !s.is_empty()) {
        return Some(s.to_owned());
    }
    val.get("message").and_then(Json::as_str).filter(|s| !s.is_empty()).map(ToOwned::to_owned)
}

/// A Claude result may omit the failure reported just before it. Only
/// rejection at an account window refuses the turn (romacs-agent-usage).
pub(super) fn claude_refusal(payload: &Json) -> bool {
    if payload["type"] == "assistant" {
        return payload["parent_tool_use_id"].is_null() && payload["error"].is_string();
    }
    let info = &payload["rate_limit_info"];
    payload["type"] == "rate_limit_event" && info["status"] == "rejected"
        && matches!(info["rateLimitType"].as_str(), Some("five_hour" | "seven_day" | "seven_day_opus" | "seven_day_sonnet"))
}

fn claude_aborted(payload: &Json) -> bool {
    payload["type"] == "result" && payload["subtype"] == "error_during_execution"
        && payload["terminal_reason"].as_str().is_some_and(|s| s.starts_with("aborted_"))
}

/// An error on the turn itself takes precedence over an interruption.
/// Claude includes diagnostic strings even on a plain interruption.
pub(super) fn turn_cut(payload: &Json) -> bool {
    if payload["method"] == "turn/completed" {
        let turn = &payload["params"]["turn"];
        return turn["status"] == "interrupted" && turn["error"].is_null();
    }
    if payload["type"] == "result" {
        return claude_aborted(payload) && payload["api_error"].is_null();
    }
    payload["result"]["stopReason"] == "cancelled" && payload["error"].is_null()
}

pub(super) fn result_error(payload: &Json) -> Option<String> {
    if claude_aborted(payload) {
        return Some("Interrupted".to_owned());
    }
    if payload.get("is_error").and_then(Json::as_bool) == Some(true) {
        if let Some(arr) = payload.get("errors").and_then(Json::as_array) {
            let joined: Vec<String> = arr
                .iter()
                .map(|v| v.as_str().map_or_else(|| v.to_string(), ToOwned::to_owned))
                .collect();
            if !joined.is_empty() {
                return Some(joined.join("; "));
            }
        }
        return payload
            .get("result")
            .and_then(Json::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| Some("error".to_owned()));
    }
    if payload.get("method").and_then(Json::as_str) == Some("turn/completed")
        && let Some(turn) = payload.pointer("/params/turn")
        && let Some(st) = turn.get("status").and_then(Json::as_str)
        && st != "completed"
    {
        return turn.get("error").and_then(rpc_error_message).or_else(|| Some(st.to_owned()));
    }
    if payload.get("type").and_then(Json::as_str) == Some("turn.failed") {
        return payload.get("error").and_then(rpc_error_message).or_else(|| Some("turn failed".to_owned()));
    }
    if let Some(stop) = payload.pointer("/result/stopReason").and_then(Json::as_str)
        && matches!(stop, "error" | "refused" | "cancelled")
    {
        return Some(if stop == "cancelled" { "Interrupted".to_owned() } else { stop.to_owned() });
    }
    payload.get("error").and_then(rpc_error_message)
}
