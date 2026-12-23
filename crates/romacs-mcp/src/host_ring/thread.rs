//! Which of Codex's threads is the session's: a subagent's turns and items
//! come on the same connection, each named by its own thread's id.

use super::classify::rpc_id_prefix;
use serde_json::Value as Json;

/// The field a notification of the session's own thread has, once known.
#[derive(Debug, Default)]
pub(super) struct OwnThread(Option<String>);

impl OwnThread {
    fn set(&mut self, id: Option<&Json>) {
        self.0 = id.and_then(Json::as_str).map(|id| format!("\"threadId\":{}", Json::from(id)));
    }

    /// Learn it from PAYLOAD, a request to Codex: a turn is asked of it.
    pub(super) fn note_input(&mut self, payload: &Json) {
        if payload.get("method").and_then(Json::as_str) == Some("turn/start")
            && let id @ Some(_) = payload.pointer("/params/threadId")
        {
            self.set(id);
        }
    }

    /// Learn it from Codex's PAYLOAD: the answer that opened it, or with none
    /// seen the first turn's.  One opened to replace it (`renew:`) is not it
    /// before the session is noted to go on there.
    pub(super) fn note_output(&mut self, payload: &Json) {
        if let id @ Some(_) = payload.pointer("/result/thread/id")
            && ["thread/start:", "thread/resume:", "thread/fork:"].iter().any(|p| rpc_id_prefix(payload, p))
        {
            self.set(id);
        } else if self.0.is_none() && payload.get("method").and_then(Json::as_str) == Some("turn/started") {
            self.set(payload.pointer("/params/threadId"));
        }
    }

    /// Learn it from Romacs's NOTE that the session goes on in another.
    pub(super) fn note_renewed(&mut self, note: &Json) {
        if note.get("type").and_then(Json::as_str) == Some("renew") {
            self.set(note.get("to"));
        }
    }

    /// Whether the record TEXT is of another thread, a subagent's.  A quote
    /// in a JSON string is escaped, so no text in it is taken for the field.
    pub(super) fn is_not_of(&self, text: &str) -> bool {
        self.0.as_ref().is_some_and(|own| text.contains("\"threadId\":\"") && !text.contains(own.as_str()))
    }
}
