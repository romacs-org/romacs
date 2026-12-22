//! What makes a page of a turn begin with an entry and cost what it shows:
//! where a streamed message begins, and its deltas read as one record.

use serde_json::Value as Json;

/// The most text one record is joined to hold, in bytes: well below what a
/// service sends a remote client of one string.
const JOINED_BYTES: usize = 16 * 1024;

/// The messages and reasoning items the main agent streamed in one turn: one
/// at a time, so that one its harness never ended ends with the next.
#[derive(Clone, Debug, Default)]
pub(super) struct Streams {
    /// The seqs of the records that begin and end each, oldest first.
    spans: Vec<(u64, Option<u64>)>,
    /// The id of the last, a Codex item's.
    id: Option<String>,
    /// Codex's thread the turn is of: another's items are a subagent's.
    thread: Option<String>,
}

impl Streams {
    /// Note where Claude's event PAYLOAD, a `stream_event`, begins or ends
    /// its message; a subagent's is not in the way of the main one's.
    pub(super) fn note_claude(&mut self, seq: u64, payload: &Json) {
        if payload.get("parent_tool_use_id").is_some_and(|parent| !parent.is_null()) {
            return;
        }
        match payload.pointer("/event/type").and_then(Json::as_str) {
            Some("message_start") => self.start(None, seq),
            Some("message_stop") => self.end_last(seq),
            _ => {}
        }
    }

    /// Note the thread of the `turn/start` request that began Codex's turn, or
    /// else of its first `turn/started`: a subagent's can come before its own.
    pub(super) fn note_codex_turn(&mut self, payload: &Json) {
        if self.thread.is_none() {
            self.thread = thread_of(payload);
        }
    }

    /// Note Codex's `item/started` PAYLOAD: only what it streams as an entry's
    /// text.
    pub(super) fn note_codex_start(&mut self, seq: u64, payload: &Json) {
        let thread = thread_of(payload);
        if self.thread.is_some() && thread.is_some() && thread != self.thread {
            return;
        }
        if matches!(payload.pointer("/params/item/type").and_then(Json::as_str), Some("agentMessage" | "reasoning"))
            && let Some(id) = payload.pointer("/params/item/id").and_then(Json::as_str)
        {
            self.start(Some(id.to_owned()), seq);
        }
    }

    /// Note that Codex's item ID ended.
    pub(super) fn note_codex_end(&mut self, id: &str, seq: u64) {
        if self.id.as_deref() == Some(id) {
            self.end_last(seq);
        }
    }

    fn start(&mut self, id: Option<String>, seq: u64) {
        self.end_last(seq);
        self.id = id;
        self.spans.push((seq, None));
    }

    fn end_last(&mut self, seq: u64) {
        if let Some((_, end @ None)) = self.spans.last_mut() {
            *end = Some(seq);
        }
    }

    /// The seq before the one of them that goes on after AFTER, or AFTER.
    pub(super) fn before_entry(&self, after: u64) -> u64 {
        let begun = self.spans.partition_point(|&(start, _)| start <= after);
        match begun.checked_sub(1).map(|last| self.spans[last]) {
            Some((start, end)) if end.is_none_or(|end| end > after) => start - 1,
            _ => after,
        }
    }
}

fn thread_of(payload: &Json) -> Option<String> {
    payload.pointer("/params/threadId").and_then(Json::as_str).map(str::to_owned)
}

/// Where in a delta's record its text is, or `None` for any other record.
fn delta_text(record: &Json) -> Option<&'static str> {
    if let Some(delta) = record.pointer("/out/event/delta") {
        return match delta.get("type")?.as_str()? {
            "text_delta" => Some("/out/event/delta/text"),
            "thinking_delta" => Some("/out/event/delta/thinking"),
            _ => None,
        };
    }
    let method = record.pointer("/out/method")?.as_str()?;
    matches!(
        method,
        "item/agentMessage/delta" | "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta"
    )
    .then_some("/out/params/delta")
}

/// Records that are deltas of one text, but for what each says of itself.
struct Run {
    /// What they all say, their text and what tells them apart left out.
    same: Json,
    text: String,
    at: &'static str,
    seq: u64,
    last: Json,
    /// The record, while the run has only one: sent as it is.
    only: Option<String>,
}

impl Run {
    fn of(line: &str) -> Option<Self> {
        if !line.contains("elta\"") {
            return None;
        }
        let last: Json = serde_json::from_str(line).ok()?;
        let at = delta_text(&last)?;
        let mut same = last.clone();
        let Json::String(text) = same.pointer_mut(at)?.take() else { return None };
        let record = same.as_object_mut()?;
        let seq = record.remove("seq")?.as_u64()?;
        record.remove("t");
        record.get_mut("out")?.as_object_mut()?.remove("uuid");
        Some(Self { same, text, at, seq, last, only: Some(line.to_owned()) })
    }

    /// Whether NEXT goes on with it in one record of a page past AFTER:
    /// what is before that is sent only for the page to be decoded.
    fn takes(&self, next: &Self, after: u64) -> bool {
        self.seq > after
            && self.at == next.at
            && self.text.len() + next.text.len() <= JOINED_BYTES
            && self.same == next.same
    }

    fn join(&mut self, next: Self) {
        self.text.push_str(&next.text);
        self.last = next.last;
        self.only = None;
    }

    fn into_record(mut self) -> String {
        if let Some(line) = self.only {
            return line;
        }
        if let Some(text) = self.last.pointer_mut(self.at) {
            *text = Json::String(self.text);
        }
        self.last.to_string()
    }
}

/// LINES, a page past AFTER, with each run of deltas of one text joined into
/// its last record, or a few.
pub(super) fn join_deltas(lines: impl IntoIterator<Item = String>, after: u64) -> Vec<String> {
    let mut joined = Vec::new();
    let mut open: Option<Run> = None;
    for line in lines {
        let next = Run::of(&line);
        match (&mut open, next) {
            (Some(run), Some(next)) if run.takes(&next, after) => run.join(next),
            (_, next) => {
                joined.extend(open.take().map(Run::into_record));
                if next.is_none() {
                    joined.push(line);
                }
                open = next;
            }
        }
    }
    joined.extend(open.map(Run::into_record));
    joined
}
