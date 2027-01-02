//! A line of Claude Code's project transcript (`CONFIG/projects/SLUG/ID.jsonl`),
//! read for what a page needs of it: whether the chat shows it, the tool
//! calls it makes or answers, whether it begins a turn, and its
//! `uuid`/`parentUuid` link, which tells a seam.  What it says is the Lisp
//! adapter's to read (`romacs-agent-claude-history--events`).

use serde_json::Value;

use crate::wire;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum Kind {
    User,
    Assistant,
    /// A streaming delta line in a Romacs journal: shown, adds bytes, does
    /// not consume the turn-line budget.
    Delta,
    /// A tool's or hook's progress: never the line a conversation goes on
    /// from (the installed CLI's `isChainParticipant` is `type !==
    /// "progress"`), but older logs name it as a parent, so it joins the
    /// window as a tool's result does.
    Progress,
    /// A compaction's boundary (`system`, `compact_boundary`): what is
    /// above it was summarized.
    Boundary,
    /// Anything else: other system lines, attachments, snapshots.
    #[default]
    Other,
}

/// What a page needs of one transcript line.
#[derive(Debug, Default)]
pub(crate) struct Record {
    pub kind: Kind,
    pub unread: Option<String>,
    pub uuid: Option<String>,
    /// The line before it in its conversation, by `parentUuid`.
    pub parent: Option<String>,
    pub sidechain: bool,
    pub meta: bool,
    /// The ids of the tool calls an assistant line makes.
    pub calls: Vec<String>,
    /// The ids of the calls a user line returns the results of.
    pub results: Vec<String>,
    /// A structural page candidate. The adapter decides what it says.
    pub prompt: bool,
    pub reply: Option<(String, bool)>, // Codex id and whether this is the typed copy
}

fn name(value: &Value) -> String {
    value.as_str().filter(|s| (1..=64).contains(&s.len())
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        && (s.len() != 36 || !crate::transcripts::is_uuid(&s.to_ascii_lowercase()))).unwrap_or("invalid").to_owned()
}

/// A steer consumed during a turn. Claude also queues task notifications,
/// which have their own mode and must never be treated as prompts.
fn queued_prompt(attachment: &Value) -> bool {
    attachment["type"] == "queued_command"
        && attachment["commandMode"] == "prompt"
        && attachment["origin"]["kind"] != "task-notification"
        && attachment["source_uuid"].as_str().is_some_and(|id| !id.is_empty())
        && match &attachment["prompt"] {
            Value::String(_) => true,
            Value::Array(blocks) => blocks.iter().any(|block| {
                block["type"] == "image" || (block["type"] == "text" && block["text"].is_string())
            }),
            _ => false,
        }
}

impl Record {
    /// The record of a transcript line's BYTES for FORMAT, or None for what is
    /// not a JSON object.
    pub fn parse_for(format: super::Format, bytes: &[u8]) -> Option<Record> {
        match format {
            super::Format::Claude => Self::parse(bytes),
            super::Format::Codex => Self::parse_codex(bytes),
            super::Format::Journal => Self::parse_journal(bytes),
        }
    }

    /// The record of a Romacs `journal.jsonl` wire record's BYTES.
    pub fn parse_journal(bytes: &[u8]) -> Option<Record> {
        let obj: Value = serde_json::from_slice(bytes).ok()?;
        let map = obj.as_object()?;
        let (kind, prompt) = if let Some(inp) = map.get("in").filter(|v| v.is_object()) {
            (Kind::User, wire::is_journal_prompt_input(inp))
        } else if let Some(out) = map.get("out").filter(|v| v.is_object()) {
            let kind = if wire::is_stream_delta_output(out) {
                Kind::Delta
            } else if out["type"] == "user" {
                Kind::User
            } else {
                Kind::Assistant
            };
            (kind, false)
        } else if map.contains_key("written") {
            (Kind::Delta, false)
        } else if map.contains_key("note") || map.contains_key("exit") || map.contains_key("err") {
            (Kind::Assistant, false)
        } else {
            (Kind::Other, false)
        };
        let (calls, results) = tool_ids(kind, obj.pointer("/out/message/content"));
        Some(Record { kind, calls, results, prompt, ..Self::default() })
    }

    /// The record of a Codex rollout line's BYTES, or None for what is not a
    /// JSON object.
    pub fn parse_codex(bytes: &[u8]) -> Option<Record> {
        Self::codex(&serde_json::from_slice(bytes).ok()?)
    }

    pub fn codex(obj: &Value) -> Option<Record> {
        obj.as_object()?;
        let p = &obj["payload"];
        let item = &p["item"];
        let call = || p["call_id"].as_str().map(str::to_owned).into_iter().collect();
        let reply = |v: &Value, typed| v["id"].as_str().filter(|id| !id.is_empty()).map(|id| (id.to_owned(), typed));
        let mut rec = Self::default();
        rec.kind = match (obj["type"].as_str().unwrap_or_default(), p["type"].as_str().unwrap_or_default()) {
            ("response_item", "message") if p["role"] == "assistant" => {
                rec.reply = reply(p, false);
                Kind::Assistant
            }
            ("response_item", "reasoning") if has_text(&p["summary"], true) => Kind::Assistant,
            ("response_item", "reasoning") if p.get("summary").is_some_and(|s| !s.is_array()) => {
                rec.unread = Some("summary".into());
                Kind::Other
            }
            ("response_item", "function_call" | "custom_tool_call") => {
                rec.calls = call();
                Kind::Assistant
            }
            ("response_item", "function_call_output" | "custom_tool_call_output") => {
                rec.results = call();
                Kind::User
            }
            ("event_msg", "user_message") => Kind::User,
            ("event_msg", "item_completed") => match item["type"].as_str() {
                Some("UserMessage") => Kind::User,
                Some("AgentMessage") if has_text(&item["content"], false) => {
                    if item["delivery"].is_null() { rec.reply = reply(item, true); }
                    Kind::Assistant
                }
                Some("CommandExecution" | "McpToolCall" | "FileChange" | "ContextCompaction") => Kind::Assistant,
                Some("AgentMessage" | "Reasoning" | "SubAgentActivity") => Kind::Other,
                _ => { rec.unread = Some(name(&item["type"])); Kind::Other }
            },
            ("turn_context", _) | ("response_item", "local_shell_call" | "web_search_call")
            | ("event_msg", "task_complete" | "turn_aborted" | "token_count") => Kind::Assistant,
            ("session_meta" | "compacted" | "inter_agent_communication_metadata" | "world_state" | "token_usage_record", _)
            | ("event_msg", "task_started" | "item_started" | "thread_settings_applied")
            | ("response_item", "message" | "reasoning" | "additional_tools" | "configuration_update") => Kind::Other,
            ("event_msg" | "response_item", _) => { rec.unread = Some(name(&p["type"])); Kind::Other }
            _ => { rec.unread = Some(name(&obj["type"])); Kind::Other }
        };
        rec.prompt = rec.kind == Kind::User && obj["type"] == "event_msg";
        Some(rec)
    }

    /// The record of a transcript line's BYTES, or None for what is not a
    /// JSON object.
    pub fn parse(bytes: &[u8]) -> Option<Record> {
        Self::claude(&serde_json::from_slice(bytes).ok()?)
    }

    pub fn claude(obj: &Value) -> Option<Record> {
        obj.as_object()?;
        let kind = match (obj["type"].as_str(), obj["subtype"].as_str()) {
            (Some("user"), _) => Kind::User,
            (Some("attachment"), _) if queued_prompt(&obj["attachment"]) => Kind::User,
            (Some("assistant"), _) => Kind::Assistant,
            (Some("progress"), _) => Kind::Progress,
            (Some("system"), Some("compact_boundary")) => Kind::Boundary,
            _ => Kind::Other,
        };
        let content = obj.pointer("/message/content");
        let (calls, results) = tool_ids(kind, content);
        let sidechain = obj["isSidechain"] == true;
        let meta = obj["isMeta"] == true && !(kind == Kind::User && obj["origin"]["kind"] == "peer");
        let prompt = obj["type"] == "user" && !sidechain && !meta && obj["isCompactSummary"] != true && !content.is_some_and(wire::has_tool_result);
        let uuid = obj["uuid"].as_str().map(str::to_owned);
        let parent = obj["parentUuid"].as_str().map(str::to_owned);
        let unread = match obj["type"].as_str() {
            Some("attachment") if kind == Kind::User && !sidechain && !meta => None,
            Some("attachment") => match obj["attachment"]["type"].as_str() {
                Some("date" | "session_context" | "skill_listing" | "agent_listing_delta" | "deferred_tools_delta"
                    | "deferred_tools_record" | "auto_mode" | "total_tokens_reminder" | "environment"
                    | "prompt_snapshot" | "model" | "credential_org" | "mcp_instructions_delta" | "instructions"
                    | "advisor_tool" | "silent_turn_reminder" | "critical_system_reminder" | "thinking_drop") => None,
                _ => Some(name(&obj["attachment"]["type"])),
            },
            Some("file-history-snapshot" | "queue-operation" | "last-prompt" | "system" | "summary" | "custom-title"
                | "ai-title" | "api-request" | "api-request-blob" | "api-request-route" | "api-request-shape" | "atis-latch"
                | "call-started" | "cost-state" | "data-flow-incomplete" | "data-flow-records" | "derived-from" | "mode"
                | "permission-mode" | "pr-link" | "session-owner" | "tools-used") => None,
            _ if kind == Kind::Other => Some(name(&obj["type"])),
            _ => None,
        };
        Some(Record { kind, unread, uuid, parent, sidechain, meta, calls, results, prompt, reply: None })
    }

    /// Whether the line is one the chat shows: a message of the session's
    /// own conversation.
    pub fn shown(&self) -> bool {
        matches!(self.kind, Kind::User | Kind::Assistant | Kind::Delta) && !self.meta && !self.sidechain
    }

    /// Whether it joins the window of the link before it rather than
    /// begins one: a tool's result (results name the line that made their
    /// call, whatever was written between) or progress.
    fn joins(&self) -> bool {
        !self.results.is_empty() || self.kind == Kind::Progress
    }

    /// The line's uuid when it is in the session's own conversation's
    /// window (`Hole::above`), and whether it joins the window before it.
    pub fn link(&self) -> Option<(&str, bool)> {
        let uuid = self.uuid.as_deref().filter(|_| !self.sidechain)?;
        Some((uuid, self.joins()))
    }

    /// The parent a seam is told by: that of a line of the session's own
    /// conversation that begins a window.
    pub fn checked_parent(&self) -> Option<&str> {
        self.parent.as_deref().filter(|_| !self.sidechain && !self.joins())
    }
}

fn has_text(parts: &Value, summary: bool) -> bool {
    parts.as_array().is_some_and(|parts| parts.iter().any(|part| {
        (!summary || part["type"] == "summary_text") && part["text"].as_str().is_some_and(|s| !s.trim().is_empty())
    }))
}

fn tool_ids(kind: Kind, content: Option<&Value>) -> (Vec<String>, Vec<String>) {
    let ids = |block_kind: &str, key: &str| -> Vec<String> {
        wire::content_block_ids(content, block_kind, key).map(str::to_owned).collect()
    };
    let calls = if kind == Kind::Assistant { ids("tool_use", "id") } else { Vec::new() };
    let results = if kind == Kind::User { ids("tool_result", "tool_use_id") } else { Vec::new() };
    (calls, results)
}

/// Whether a record too long to read is one the chat shows for FORMAT.
pub(crate) fn sniff_shown_for(format: super::Format, head: &[u8]) -> bool {
    match format {
        super::Format::Claude => sniff_shown(head),
        super::Format::Codex => sniff_shown_codex(head),
        super::Format::Journal => true,
    }
}

fn sniff_shown_codex(head: &[u8]) -> bool {
    let mut keys = Keys { text: head, at: 0, started: false };
    while let Some(Ok((key, value))) = keys.next() {
        if key == "type"
            && let Scalar::Text(kind) = value
        {
            return matches!(kind.as_str(), "response_item" | "event_msg" | "turn_context");
        }
    }
    true
}

/// Whether a record too long to read, by its first bytes HEAD, is one the
/// chat would show: its top-level `isSidechain`, `isMeta` and `type` as far
/// as HEAD has them, else the key HEAD ends in (an assistant line writes
/// `message` before `type`, an attachment line `attachment`).  What HEAD
/// does not tell is shown.
pub(crate) fn sniff_shown(head: &[u8]) -> bool {
    let mut keys = Keys { text: head, at: 0, started: false };
    let mut kind = None;
    let cut = loop {
        match keys.next() {
            Some(Ok((key, value))) => match (key.as_str(), value) {
                ("isSidechain" | "isMeta", Scalar::True) => return false,
                ("type", Scalar::Text(text)) => kind = Some(text),
                _ => {}
            },
            Some(Err(key)) => break key,
            None => break None,
        }
    };
    match (kind.as_deref(), cut.as_deref()) {
        (Some(kind), _) => matches!(kind, "user" | "assistant"),
        (None, Some("attachment")) => false,
        _ => true,
    }
}

/// A value as far as a sniff needs it.
enum Scalar {
    True,
    Text(String),
    Other,
}

/// A JSON object's top-level keys and values, read from a prefix of it.
struct Keys<'t> {
    text: &'t [u8],
    at: usize,
    /// Whether the object's `{` was read.
    started: bool,
}

impl Keys<'_> {
    /// The next key and its value; `Err` with the key whose value the text
    /// ends inside (None when it ends in a key or is no object); None at the
    /// object's end.
    fn next(&mut self) -> Option<Result<(String, Scalar), Option<String>>> {
        self.space();
        let open = if self.started { b',' } else { b'{' };
        if self.started && self.text.get(self.at) == Some(&b'}') {
            return None;
        }
        if self.text.get(self.at) != Some(&open) {
            return Some(Err(None));
        }
        self.at += 1;
        self.started = true;
        self.space();
        let Some(key) = self.string() else { return Some(Err(None)) };
        self.space();
        if self.text.get(self.at) != Some(&b':') {
            return Some(Err(None));
        }
        self.at += 1;
        self.space();
        Some(self.value().ok_or(Some(key.clone())).map(|value| (key, value)))
    }

    fn space(&mut self) {
        while self.text.get(self.at).is_some_and(u8::is_ascii_whitespace) {
            self.at += 1;
        }
    }

    /// A string at the cursor, its escapes kept but for `\"`; None when it
    /// is cut.
    fn string(&mut self) -> Option<String> {
        if self.text.get(self.at) != Some(&b'"') {
            return None;
        }
        let mut out = Vec::new();
        let mut i = self.at + 1;
        loop {
            match *self.text.get(i)? {
                b'"' => break,
                b'\\' => {
                    out.push(*self.text.get(i + 1)?);
                    i += 2;
                }
                byte => {
                    out.push(byte);
                    i += 1;
                }
            }
        }
        self.at = i + 1;
        String::from_utf8(out).ok()
    }

    /// The value at the cursor, passed over; None when it is cut.
    fn value(&mut self) -> Option<Scalar> {
        match *self.text.get(self.at)? {
            b'"' => self.string().map(Scalar::Text),
            b'{' | b'[' => self.nested().then_some(Scalar::Other),
            _ => {
                let rest = &self.text[self.at..];
                let len = rest.iter().position(|b| matches!(b, b',' | b'}' | b' ' | b'\n' | b'\t' | b'\r'))?;
                self.at += len;
                Some(if &rest[..len] == b"true" { Scalar::True } else { Scalar::Other })
            }
        }
    }

    /// Pass over the object or array at the cursor: whether it ends.
    fn nested(&mut self) -> bool {
        let mut depth = 0usize;
        while let Some(&byte) = self.text.get(self.at) {
            match byte {
                b'"' => {
                    if self.string().is_none() {
                        return false;
                    }
                    continue;
                }
                b'{' | b'[' => depth += 1,
                b'}' | b']' => {
                    depth -= 1;
                    if depth == 0 {
                        self.at += 1;
                        return true;
                    }
                }
                _ => {}
            }
            self.at += 1;
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn user(content: &Value) -> Record {
        Record::parse(json!({"type": "user", "uuid": "u", "message": {"role": "user", "content": content}}).to_string().as_bytes())
            .unwrap()
    }

    #[test]
    fn user_text_cannot_change_a_page_candidate() {
        assert!(user(&json!("fix the build")).prompt);
        assert!(user(&json!([{"type": "text", "text": "  look at this"}, {"type": "image"}])).prompt);
        assert!(user(&json!("Delegated task 3 finished")).prompt);
        assert!(user(&json!("<task-notification><status>done</status></task-notification>")).prompt);
        assert!(user(&json!("\n<romacs-message from=\"x\">hi</romacs-message>")).prompt);
        assert!(user(&json!("<romacs-messages>")).prompt);
        assert!(user(&json!("<command-name>/clear</command-name>")).prompt);
        assert!(user(&json!("<local-command-stdout>ok</local-command-stdout>")).prompt);
        assert!(user(&json!("# AGENTS.md instructions for /x")).prompt);
        assert!(user(&json!("   ")).prompt);
        assert!(!user(&json!([{"type": "tool_result"}, {"type": "text", "text": "also"}])).prompt);
        assert!(!user(&json!([{"type": "tool_result", "tool_use_id": "t", "content": "out"}])).prompt);
    }

    #[test]
    fn meta_sidechain_and_summaries_begin_no_turn() {
        let line = |extra: Value| {
            let mut object = json!({"type": "user", "uuid": "u", "message": {"content": "hello"}});
            object.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            Record::parse(object.to_string().as_bytes()).unwrap()
        };
        assert!(line(json!({})).prompt);
        assert!(!line(json!({"isMeta": true})).prompt);
        assert!(!line(json!({"isSidechain": true})).prompt);
        let summary = line(json!({"isCompactSummary": true}));
        assert!(!summary.prompt && summary.shown());
    }

    #[test]
    fn calls_results_links_and_checks() {
        let reply = Record::parse(
            json!({"type": "assistant", "uuid": "a", "parentUuid": "p",
                   "message": {"id": "msg_1", "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {}}]}})
            .to_string()
            .as_bytes(),
        )
        .unwrap();
        assert_eq!((reply.kind, reply.calls.as_slice()), (Kind::Assistant, &["t1".to_owned()][..]));
        assert_eq!((reply.checked_parent(), reply.link()), (Some("p"), Some(("a", false))));
        let result = Record::parse(
            br#"{"type":"user","uuid":"r","parentUuid":"a","message":{"content":[{"type":"tool_result","tool_use_id":"t1"}]}}"#,
        )
        .unwrap();
        assert_eq!((result.checked_parent(), result.link()), (None, Some(("r", true))));
        let progress = Record::parse(br#"{"type":"progress","uuid":"g","parentUuid":"a"}"#).unwrap();
        assert_eq!((progress.link(), progress.checked_parent(), progress.shown()), (Some(("g", true)), None, false));
        let side = Record::parse(br#"{"type":"user","uuid":"s","parentUuid":"x","isSidechain":true,"message":{"content":"x"}}"#).unwrap();
        assert_eq!((side.link(), side.checked_parent()), (None, None));
        let boundary = Record::parse(
            br#"{"type":"system","subtype":"compact_boundary","uuid":"b","parentUuid":null,"logicalParentUuid":"old"}"#,
        )
        .unwrap();
        assert_eq!((boundary.kind, boundary.checked_parent(), boundary.shown()), (Kind::Boundary, None, false));
        assert_eq!(boundary.link(), Some(("b", false)));
        let orphan = Record::parse(br#"{"type":"assistant","parentUuid":"tip","message":{"content":"x"}}"#).unwrap();
        assert_eq!((orphan.link(), orphan.checked_parent()), (None, Some("tip")));
        assert!(Record::parse(b"not json").is_none());
        assert!(Record::parse(b"[1]").is_none());
    }

    #[test]
    fn a_sniff_reads_what_the_head_tells() {
        let cut = |text: &str| sniff_shown(&text.as_bytes()[..text.len() - 8]);
        assert!(cut(r#"{"parentUuid":"p","isSidechain":false,"promptId":"x","type":"user","message":{"content":"xxxxxxxxxxxx"}}"#));
        assert!(cut(r#"{"parentUuid":"p","isSidechain":false,"message":{"content":[{"type":"text","text":"xxxxxxxxxxxxx"}]}}"#));
        assert!(!cut(r#"{"parentUuid":"p","isSidechain":false,"attachment":{"type":"file","content":"xxxxxxxxxxxx"}}"#));
        assert!(!cut(r#"{"parentUuid":"p","isSidechain":true,"message":{"content":"xxxxxxxxxxxxxxxxxxxxxxx"}}"#));
        assert!(!cut(r#"{"type":"user","isMeta":true,"message":{"content":"xxxxxxxxxxxxxxxxxxxxxxxxxxxx"}}"#));
        assert!(!cut(r#"{"type":"progress","data":{"type":"hook_progress","output":"xxxxxxxxxxxxxxxxx"}}"#));
        assert!(cut(r#"{"type":"assistant","n":1.5,"ok":true,"x":[1,{"a":"}"}],"message":{"content":"xxxxxxxx"}}"#));
        assert!(sniff_shown(b"garbage"));
        assert!(sniff_shown(br#"{"parentUuid":"p","isSid"#));
        assert!(sniff_shown(br#"{"a":"\"}","type":"assistant"}"#));
    }

    #[test]
    fn codex_rollout_parse_and_sniff() {
        let bad = Record::parse_codex(br#"{"type":"response_item","payload":{"type":"reasoning","summary":42}}"#).unwrap();
        assert_eq!(bad.unread.as_deref(), Some("summary"));
        let meta = Record::parse_codex(br#"{"type":"session_meta","payload":{"id":"t1"}}"#).unwrap();
        assert!(!meta.shown());
        let prompt = Record::parse_codex(br#"{"type":"event_msg","payload":{"type":"user_message","message":"hello"}}"#).unwrap();
        assert!((prompt.shown(), prompt.prompt) == (true, true));
        let call = Record::parse_codex(br#"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{}"}}"#).unwrap();
        assert_eq!((call.shown(), call.calls.as_slice()), (true, &["c1".to_owned()][..]));
        let out = Record::parse_codex(br#"{"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"ok"}}"#).unwrap();
        assert_eq!((out.shown(), out.results.as_slice()), (true, &["c1".to_owned()][..]));
        assert!(!Record::parse_codex(br#"{"type":"response_item","payload":{"type":"message","role":"user","content":"hello"}}"#).unwrap().shown());
        assert!(!sniff_shown_codex(br#"{"timestamp":"t","type":"session_meta","payload":{"#));
        assert!(sniff_shown_codex(br#"{"timestamp":"t","type":"response_item","payload":{"#));
    }
}
