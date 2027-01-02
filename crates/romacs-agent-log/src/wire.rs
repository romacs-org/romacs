//! Pure JSON wire-record predicates and byte prefilter markers shared across
//! the session supervisor (`host_ring`), `journal.jsonl` scanners, and the
//! transcript pager.

use memchr::memmem;
use serde::Deserialize;
use serde_json::Value as Json;

/// Prefix of a journal output record line.
pub const OUT_PREFIX: &[u8] = br#"{"out":"#;
/// Prefix of a journal input record line.
pub const IN_PREFIX: &[u8] = br#"{"in":"#;
/// Prefix of a journal note record line.
pub const NOTE_PREFIX: &[u8] = br#"{"note":"#;
/// Prefix of a journal exit record line.
pub const EXIT_PREFIX: &[u8] = br#"{"exit":"#;

/// JSON-RPC id prefix for ACP `session/prompt` requests and replies.
pub const ACP_PROMPT_ID_PREFIX: &str = "session/prompt:";
/// JSON-RPC id prefix for Codex `turn/start` requests and replies.
pub const TURN_START_ID_PREFIX: &str = "turn/start:";

/// Byte prefilter for ACP `session/prompt` id fields.
pub const ACP_PROMPT_ID_MARKER: &[u8] = br#""id":"session/prompt:"#;
/// Byte prefilter for ACP `session/prompt` method fields.
pub const ACP_PROMPT_METHOD_MARKER: &[u8] = br#""method":"session/prompt""#;
/// Byte prefilter matching either ACP `session/prompt` method or id fields.
pub const ACP_PROMPT_MARKER: &[u8] = br#""session/prompt"#;
/// Byte prefilter for Codex `turn/start` id fields.
pub const TURN_START_ID_MARKER: &[u8] = br#""id":"turn/start:"#;
/// Byte prefilter for Codex subagent `rootTurnId` fields.
pub const ROOT_TURN_ID_MARKER: &[u8] = br#""rootTurnId":"#;
/// Byte prefilter for `run` note records.
pub const NOTE_TYPE_RUN_MARKER: &[u8] = br#""type":"run""#;
/// Byte prefilter for `renew` note records.
pub const NOTE_TYPE_RENEW_MARKER: &[u8] = br#""type":"renew""#;
/// Byte prefilter for `exit` record keys.
pub const EXIT_KEY_MARKER: &[u8] = br#""exit""#;
/// Byte prefilter for `renew` strings in journal records.
pub const RENEW_MARKER: &[u8] = br#""renew""#;

/// Codex and Claude turn-end byte markers. Quotes inside JSON strings are
/// escaped, so these markers cannot match message text.
pub const TURN_END_MARKERS: [&[u8]; 4] = [
    br#""method":"turn/completed""#,
    br#""type":"result""#,
    br#""type":"turn.completed""#,
    br#""type":"turn.failed""#,
];

/// Direct JSON-RPC `id` and optional `method` of an ACP `session/prompt` payload.
#[derive(Debug, PartialEq, Eq, Deserialize)]
pub struct AcpPrompt {
    pub id: String,
    pub method: Option<String>,
}

/// Whether `payload`'s string `id` field begins with `prefix`.
#[must_use]
pub fn rpc_id_prefix(payload: &Json, prefix: &str) -> bool {
    payload.get("id").and_then(Json::as_str).is_some_and(|s| s.starts_with(prefix))
}

/// Whether `kind` or `method` unconditionally ends a turn across Claude and Codex.
#[must_use]
pub fn is_unconditional_turn_end(kind: Option<&str>, method: Option<&str>) -> bool {
    matches!(kind, Some("result" | "turn.completed" | "turn.failed")) || method == Some("turn/completed")
}

/// Whether `payload` is an ACP `session/prompt` reply carrying a `stopReason` or error.
#[must_use]
pub fn is_agy_prompt_reply(payload: &Json) -> bool {
    payload.pointer("/result/stopReason").is_some()
        || (payload.get("error").is_some() && rpc_id_prefix(payload, ACP_PROMPT_ID_PREFIX))
}

/// Whether `payload` is a `turn/start` reply carrying any `error` member.
#[must_use]
pub fn is_turn_start_error(payload: &Json) -> bool {
    payload.get("error").is_some() && rpc_id_prefix(payload, TURN_START_ID_PREFIX)
}

/// Whether `payload` is a `turn/start` reply whose `error` member is a JSON object.
#[must_use]
pub fn is_turn_start_error_object(payload: &Json) -> bool {
    rpc_id_prefix(payload, TURN_START_ID_PREFIX) && payload["error"].is_object()
}

/// Whether `payload` is an ACP `session/prompt` request object.
#[must_use]
pub fn is_acp_prompt_request(payload: &Json) -> bool {
    payload.get("method").and_then(Json::as_str) == Some("session/prompt")
}

/// The `session/prompt:*` id of an ACP reply payload (one with no `method` field).
#[must_use]
pub fn acp_prompt_reply_id(payload: &Json) -> Option<&str> {
    let id = payload.get("id").and_then(Json::as_str)?;
    (id.starts_with(ACP_PROMPT_ID_PREFIX) && payload.get("method").is_none_or(Json::is_null)).then_some(id)
}

/// Inspect only direct `id` and `method` fields of a candidate ACP payload,
/// skipping prompt bodies, returning `Some` when `id` starts with `session/prompt:`.
#[must_use]
pub fn parse_acp_prompt_bytes(payload: &[u8]) -> Option<AcpPrompt> {
    let rpc = AcpPrompt::deserialize(&mut serde_json::Deserializer::from_slice(payload)).ok()?;
    rpc.id.starts_with(ACP_PROMPT_ID_PREFIX).then_some(rpc)
}

/// Whether decoded journal `record` belongs to a Codex subagent turn
/// (`rootTurnId` present and distinct from `id`).
#[must_use]
pub fn is_codex_subagent_turn_record(record: &Json) -> bool {
    let turn = |field| record.pointer("/out/params/turn")?.get(field)?.as_str();
    turn("rootTurnId").is_some_and(|root| turn("id") != Some(root))
}

/// Whether raw journal `line` belongs to a Codex subagent turn.
#[must_use]
pub fn is_codex_subagent_turn_line(line: &[u8]) -> bool {
    memmem::find(line, ROOT_TURN_ID_MARKER).is_some()
        && serde_json::from_slice::<Json>(line).is_ok_and(|record| is_codex_subagent_turn_record(&record))
}

/// Whether JSON-RPC `method` opens a turn (`turn/start` or `session/prompt`).
#[must_use]
pub fn is_rpc_turn_start_method(method: Option<&str>) -> bool {
    matches!(method, Some("turn/start" | "session/prompt"))
}

/// Whether an input `payload` opens a turn for the host ring tracker.
#[must_use]
pub fn is_input_turn_start(payload: &Json) -> bool {
    payload.get("type").and_then(Json::as_str) == Some("user")
        || is_rpc_turn_start_method(payload.get("method").and_then(Json::as_str))
        || payload.get("prompt").is_some()
}

/// Whether a Claude message `content` value contains a `tool_result` block.
#[must_use]
pub fn has_tool_result(content: &Json) -> bool {
    content.as_array().is_some_and(|blocks| blocks.iter().any(|b| b["type"] == "tool_result"))
}

/// Whether a journal `in` payload is a user prompt candidate for paging.
#[must_use]
pub fn is_journal_prompt_input(payload: &Json) -> bool {
    is_rpc_turn_start_method(payload.get("method").and_then(Json::as_str))
        || (payload.get("type").and_then(Json::as_str) == Some("user")
            && payload.pointer("/message/content").is_some_and(|c| !has_tool_result(c)))
}

/// Whether a journal `out` payload is a streaming delta line.
#[must_use]
pub fn is_stream_delta_output(out: &Json) -> bool {
    let method = out.get("method").and_then(Json::as_str);
    let update = out.pointer("/params/update/sessionUpdate").and_then(Json::as_str);
    matches!(
        method,
        Some(
            "item/agentMessage/delta"
                | "item/reasoning/summaryTextDelta"
                | "item/reasoning/textDelta"
                | "item/plan/delta"
                | "item/commandExecution/outputDelta"
                | "item/fileChange/outputDelta"
        )
    ) || matches!(update, Some("agent_message_chunk" | "agent_thought_chunk"))
        || out.get("type").and_then(Json::as_str) == Some("stream_event")
}

/// The string ids in `field` of content blocks whose `type` equals `kind`.
pub fn content_block_ids<'a>(content: Option<&'a Json>, kind: &'a str, field: &'a str) -> impl Iterator<Item = &'a str> {
    content
        .and_then(Json::as_array)
        .into_iter()
        .flatten()
        .filter(move |block| block.get("type").and_then(Json::as_str) == Some(kind))
        .filter_map(move |block| block.get(field)?.as_str())
}

/// The ids Claude's message `payload` gives in `field` of its content blocks of `kind`.
pub fn claude_block_ids<'a>(payload: &'a Json, kind: &'a str, field: &'a str) -> impl Iterator<Item = &'a str> {
    content_block_ids(payload.pointer("/message/content"), kind, field)
}

/// The string `note.type` of a decoded journal `record`, if it is a note object.
#[must_use]
pub fn note_type(record: &Json) -> Option<&str> {
    record.get("note")?.get("type")?.as_str()
}

/// Whether decoded journal `record` is a note of `kind`.
#[must_use]
pub fn is_note_type(record: &Json, kind: &str) -> bool {
    note_type(record) == Some(kind)
}

/// Whether raw journal `line` is a `run` or `renew` note boundary.
#[must_use]
pub fn is_run_or_renew_note_line(line: &[u8]) -> bool {
    line.starts_with(NOTE_PREFIX)
        && (memmem::find(line, NOTE_TYPE_RUN_MARKER).is_some()
            || memmem::find(line, NOTE_TYPE_RENEW_MARKER).is_some())
        && serde_json::from_slice::<Json>(line)
            .is_ok_and(|record| matches!(note_type(&record), Some("run" | "renew")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn turn_end_and_rpc_predicates_match_expected_shapes() {
        assert!(is_unconditional_turn_end(Some("result"), None));
        assert!(is_unconditional_turn_end(Some("turn.completed"), None));
        assert!(is_unconditional_turn_end(Some("turn.failed"), None));
        assert!(is_unconditional_turn_end(None, Some("turn/completed")));
        assert!(!is_unconditional_turn_end(Some("assistant"), Some("turn/started")));

        assert!(is_agy_prompt_reply(&json!({"result": {"stopReason": "end_turn"}})));
        assert!(is_agy_prompt_reply(&json!({"id": "session/prompt:3", "error": {"code": -1}})));
        assert!(!is_agy_prompt_reply(&json!({"id": "other:3", "error": {"code": -1}})));
        assert!(!is_agy_prompt_reply(&json!({"id": "session/prompt:3", "result": {}})));

        let err_obj = json!({"id": "turn/start:9", "error": {"message": "refused"}});
        let err_null = json!({"id": "turn/start:9", "error": null});
        assert!(is_turn_start_error(&err_obj));
        assert!(is_turn_start_error_object(&err_obj));
        assert!(is_turn_start_error(&err_null));
        assert!(!is_turn_start_error_object(&err_null));
        assert!(!is_turn_start_error(&json!({"id": "turn/start:9", "result": {}})));
    }

    #[test]
    fn acp_prompt_request_reply_and_bytes_helpers() {
        let request = json!({"id": "session/prompt:1", "method": "session/prompt"});
        let reply = json!({"id": "session/prompt:1", "result": {"stopReason": "end_turn"}});
        let reply_null_method = json!({"id": "session/prompt:2", "method": null, "error": {}});
        assert!(is_acp_prompt_request(&request));
        assert!(!is_acp_prompt_request(&reply));
        assert_eq!(acp_prompt_reply_id(&request), None);
        assert_eq!(acp_prompt_reply_id(&reply), Some("session/prompt:1"));
        assert_eq!(acp_prompt_reply_id(&reply_null_method), Some("session/prompt:2"));
        assert_eq!(acp_prompt_reply_id(&json!({"id": "other:1"})), None);

        assert_eq!(
            parse_acp_prompt_bytes(br#"{"id":"session/prompt:7","method":"session/prompt","params":{"big":[1,2,3]}}"#),
            Some(AcpPrompt { id: "session/prompt:7".into(), method: Some("session/prompt".into()) })
        );
        assert_eq!(
            parse_acp_prompt_bytes(br#"{"id":"session/prompt:7","result":{"stopReason":"end_turn"}}"#),
            Some(AcpPrompt { id: "session/prompt:7".into(), method: None })
        );
        assert_eq!(parse_acp_prompt_bytes(br#"{"id":"other:7","method":"session/prompt"}"#), None);
    }

    #[test]
    fn subagent_and_note_predicates() {
        let sub = br#"{"out":{"method":"turn/completed","params":{"turn":{"id":"t2","rootTurnId":"t1"}}},"seq":6}"#;
        let root = br#"{"out":{"method":"turn/completed","params":{"turn":{"id":"t1","rootTurnId":"t1"}}},"seq":6}"#;
        let plain = br#"{"out":{"method":"turn/completed","params":{"turn":{"id":"t1"}}},"seq":6}"#;
        assert!(is_codex_subagent_turn_line(sub));
        assert!(!is_codex_subagent_turn_line(root));
        assert!(!is_codex_subagent_turn_line(plain));

        assert!(is_run_or_renew_note_line(br#"{"note":{"type":"run"},"seq":1}"#));
        assert!(is_run_or_renew_note_line(br#"{"note":{"type":"renew"},"seq":2}"#));
        assert!(!is_run_or_renew_note_line(br#"{"note":{"type":"cwd"},"seq":3}"#));
        assert!(!is_run_or_renew_note_line(br#"{"out":{"type":"run"},"seq":4}"#));
        assert!(is_note_type(&json!({"note": {"type": "cwd"}}), "cwd"));
        assert!(!is_note_type(&json!({"note": "cwd"}), "cwd"));
    }

    #[test]
    fn input_delta_and_block_id_predicates() {
        assert!(is_input_turn_start(&json!({"type": "user"})));
        assert!(is_input_turn_start(&json!({"method": "turn/start"})));
        assert!(is_input_turn_start(&json!({"method": "session/prompt"})));
        assert!(is_input_turn_start(&json!({"prompt": "hi"})));
        assert!(!is_input_turn_start(&json!({"method": "turn/steer"})));

        assert!(is_journal_prompt_input(&json!({"method": "turn/start"})));
        assert!(is_journal_prompt_input(&json!({"type": "user", "message": {"content": "hello"}})));
        assert!(!is_journal_prompt_input(&json!({"type": "user", "message": {"content": [{"type": "tool_result"}]}})));
        assert!(!is_journal_prompt_input(&json!({"type": "user"})));

        assert!(is_stream_delta_output(&json!({"method": "item/agentMessage/delta"})));
        assert!(is_stream_delta_output(&json!({"params": {"update": {"sessionUpdate": "agent_thought_chunk"}}})));
        assert!(is_stream_delta_output(&json!({"type": "stream_event"})));
        assert!(!is_stream_delta_output(&json!({"type": "assistant"})));

        let msg = json!({"message": {"content": [
            {"type": "tool_use", "id": "c1"},
            {"type": "tool_result", "tool_use_id": "c1"},
            {"type": "tool_use", "id": "c2"},
        ]}});
        let calls: Vec<&str> = claude_block_ids(&msg, "tool_use", "id").collect();
        let results: Vec<&str> = claude_block_ids(&msg, "tool_result", "tool_use_id").collect();
        assert_eq!(calls, ["c1", "c2"]);
        assert_eq!(results, ["c1"]);
    }
}
