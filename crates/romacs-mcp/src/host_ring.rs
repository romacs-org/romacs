//! Memory-only whole-turn ring and atomic `status.json` for `romacs-agent-host --ring`,
//! and a journal host's hot tail: what a cold attach (`from` 0) replays of it.
//!
//! Keeps the handshake, unevidenced turns, unanswered asks and idle notes.
//! Cold attach also keeps the last pruned turn. Chat keeps a bounded set
//! of selection notes keyed to native prompts after their turns are pruned.
//! A finished turn is pruned only when its start `uuid` is in the log
//! and either its final wire record's `uuid` is in the log (at or after its
//! start) or the next turn's start `uuid` is in the log (after its start).
//!
//! `chat_snapshot` returns one atomic cut: `logEnd` (always an exact byte
//! offset in `logPath`, never `null`/EOF — strictly before the oldest held
//! turn, or the host's last verified complete newline offset when empty),
//! all held ring records + unanswered asks, and the host's current `seq`.
//! Nothing of the ring is written to disk, and no background poll runs.

mod classify;
mod log;
mod page;
mod retention;
mod snapshot;
mod thread;
#[cfg(test)]
mod tests;

pub use snapshot::SnapshotQuery;
use snapshot::{TurnAnchors, insert_slice};
use thread::OwnThread;

use classify::{
    Handshake, answer_id, ask_id, handshake_model, is_agy_prompt_reply,
    is_claude_turn_start, is_codex_plan_offer, is_handshake_error, is_input_turn_start,
    parse_field, resolved_ask_id, result_error, rpc_error_message,
};
use serde_json::{Value as Json, json};
use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::path::{Path, PathBuf};

/// High-water reservation stride persisted to `status.json` before advancing
/// past it, so a crash never reuses a sequence number.
const SEQ_RESERVE: u64 = 4096;

/// Maximum handshake records kept for one run.
const HANDSHAKE_CAP: usize = 64;

/// Bound each stream independently so idle notes cannot evict task completions.
const PENDING_CAP: usize = 256;

fn push_pending<T>(queue: &mut VecDeque<T>, rec: impl Into<T>) {
    if queue.len() >= PENDING_CAP {
        queue.pop_front();
    }
    queue.push_back(rec.into());
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostState {
    Starting,
    Running,
    Ask,
    Idle,
    Unstarted,
    Exited,
}

impl HostState {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Starting => "starting",
            Self::Running => "running",
            Self::Ask => "ask",
            Self::Idle => "idle",
            Self::Unstarted => "unstarted",
            Self::Exited => "exited",
        }
    }
}

#[derive(Clone, Debug)]
struct RingEntry {
    seq: u64,
    text: String,
}

#[derive(Clone, Debug)]
struct RingTurn {
    // Records retained between turns can precede the event that opened this turn.
    start_seq: u64,
    start_uuid: Option<String>,
    start_log_offset: Option<u64>,
    end_uuid: Option<String>,
    finished: bool,
    records: Vec<RingEntry>,
    anchors: TurnAnchors,
}

impl RingTurn {
    fn new(start_seq: u64, start_uuid: Option<String>, start_log_offset: Option<u64>) -> Self {
        Self {
            start_seq,
            start_uuid,
            start_log_offset,
            end_uuid: None,
            finished: false,
            records: Vec::new(),
            anchors: TurnAnchors::default(),
        }
    }
}

struct PendingAsk {
    entry: RingEntry,
    prompt: Option<String>,
}

// Only a cut turn resumed without a prompt makes the first init both
// handshake and turn start. Later inits always start work when idle.
#[derive(Clone, Copy, PartialEq, Eq)]
enum ClaudeInit {
    Startup,
    Resuming,
    Seen,
}

/// The next handover follows the last input, even across turns the
/// harness starts on its own. See romacs-agent--handover-next.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Handover {
    Continue,
    Refused,
    Cut,
}

#[derive(Clone, Copy)]
enum HandoverEvent<'a> {
    Input(Option<&'a str>),
    Refusal,
    End(bool),
    LostRun,
}

impl Handover {
    fn after(self, event: HandoverEvent<'_>) -> Self {
        use HandoverEvent::{End, Input, LostRun, Refusal};
        match event {
            Input(Some("switch-report")) | LostRun => Self::Cut,
            Input(_) => Self::Continue,
            Refusal if self == Self::Continue => Self::Refused,
            End(true) if self == Self::Continue => Self::Cut,
            _ => self,
        }
    }
}

/// Lifecycle state and unanswered requests shared by status and replay.
/// Both journal and memory-only hosts publish it through the ring.
pub struct StatusTracker {
    dir: PathBuf,
    harness: String,
    host_run: String,
    state: HostState,
    seq: u64,
    seq_reserved: u64,
    last_turn_seq: Option<u64>,
    done_seq: u64,
    turns: u64,
    in_turn: bool,
    handover: Handover,
    init: ClaudeInit,
    active_prompt: Option<String>,
    superseded_prompts: VecDeque<String>,
    plan_offer: Option<u64>,
    asks: BTreeMap<String, PendingAsk>,
    attention: BTreeSet<String>,
    failed: Option<String>,
    exit_code: Option<i32>,
    model: Option<String>,
    last_request: u64,
}

impl StatusTracker {
    /// The last prompt's request id is above `request_floor` and the last one
    /// a `status.json` there kept, so a new run's never reuses one.
    pub fn new_unwritten(dir: &Path, base_seq: u64, request_floor: u64, harness: String, host_run: String) -> Self {
        let previous = read_json(dir, "status.json");
        let done_seq = previous["doneSeq"].as_u64().unwrap_or(0);
        // A killed supervisor leaves no exit record for its open turn.
        let unfinished = previous["turnSeq"].as_u64().is_some_and(|seq| seq > done_seq);
        Self {
            dir: dir.to_path_buf(),
            harness,
            host_run,
            state: HostState::Starting,
            seq: base_seq,
            seq_reserved: base_seq.saturating_add(SEQ_RESERVE),
            last_turn_seq: None,
            done_seq,
            turns: previous["turns"].as_u64().unwrap_or(0),
            in_turn: false,
            handover: if unfinished || previous["lastTurnCut"] == true { Handover::Cut } else { Handover::Continue },
            init: ClaudeInit::Startup,
            active_prompt: None,
            superseded_prompts: VecDeque::new(),
            plan_offer: None,
            asks: BTreeMap::new(),
            attention: BTreeSet::new(),
            failed: None,
            exit_code: None,
            model: None,
            last_request: previous["lastRequest"].as_u64().unwrap_or(0).max(request_floor),
        }
    }

    fn apply_note(&mut self, note: &Json) -> bool {
        let kind = note.get("type").and_then(Json::as_str);
        if kind == Some("run") && note["resumeTurn"] == true {
            self.init = ClaudeInit::Resuming;
        }
        let clear = matches!(kind, Some("rollback" | "mode"))
            || (kind == Some("plan") && note.get("on").and_then(Json::as_bool) == Some(false));
        clear && self.plan_offer.take().is_some()
    }

    fn apply_in(&mut self, seq: u64, payload: &Json) -> (bool, Option<RingEntry>) {
        let request = payload.get("romacsRequest").and_then(Json::as_u64).unwrap_or(0);
        let mut dirty = request > self.last_request;
        self.last_request = self.last_request.max(request);
        let resolved_ask = answer_id(payload).and_then(|id| self.resolve_ask(&id));
        dirty |= resolved_ask.is_some();
        let prompt = payload["method"] == "session/prompt";
        if prompt {
            let id = payload.get("id").and_then(Json::as_str).map(ToOwned::to_owned);
            if let Some(old) = self.active_prompt.take()
                && id.as_deref() != Some(old.as_str())
            {
                self.superseded_prompts.retain(|s| s != &old);
                self.superseded_prompts.push_front(old);
                self.superseded_prompts.truncate(16);
            }
            self.active_prompt = id;
        }
        let input = is_input_turn_start(payload);
        if input || payload["method"] == "turn/steer" {
            self.handover = self.handover.after(HandoverEvent::Input(payload["romacsOwn"].as_str()));
            dirty = true;
        }
        if prompt || (input && !self.in_turn) {
            self.begin_turn(seq);
        }
        (dirty, resolved_ask)
    }

    fn consume_agy_prompt_reply(&mut self, payload: &Json) -> bool {
        if !is_agy_prompt_reply(payload) {
            return false;
        }
        let id = payload.get("id").and_then(Json::as_str);
        // Even a superseded prompt closes its own requests. An ask made
        // while detached has no prompt and survives every turn boundary.
        if self.harness == "agy" && let Some(id) = id {
            self.asks.retain(|key, ask| {
                let keep = ask.prompt.as_deref() != Some(id);
                if !keep {
                    self.attention.remove(key);
                }
                keep
            });
            self.refresh_attention();
        }
        if let Some(id) = id
            && self.superseded_prompts.iter().any(|s| s == id)
        {
            self.superseded_prompts.retain(|s| s != id);
            return true;
        }
        if let Some(active) = self.active_prompt.as_deref()
            && id.is_some_and(|i| i != active)
        {
            return true;
        }
        self.active_prompt = None;
        false
    }

    fn apply_out(
        &mut self,
        rec: &RingRecord<'_>,
        kind: Option<&str>,
        method: Option<&str>,
        payload: &Json,
        handshake: Handshake,
    ) -> (bool, Option<RingEntry>) {
        let seq = rec.seq;
        let mut dirty = false;
        if is_codex_plan_offer(method, payload) {
            self.plan_offer = Some(seq);
            dirty = true;
        }
        if !self.in_turn
            && (method == Some("turn/started") || is_claude_turn_start(&self.harness, kind, payload, self.init != ClaudeInit::Startup))
        {
            self.begin_turn(seq);
            dirty = true;
        }
        if self.harness == "claude" && classify::claude_refusal(payload) {
            self.handover = self.handover.after(HandoverEvent::Refusal);
        }
        let resolved_ask = resolved_ask_id(method, payload).and_then(|id| self.resolve_ask(&id));
        dirty |= resolved_ask.is_some();
        if let Some(id) = ask_id(kind, payload) {
            // Automatic replies also need replay, even outside a turn.
            if classify::needs_attention(payload) {
                self.attention.insert(id.clone());
                self.state = HostState::Ask;
            } else {
                self.clear_attention(&id);
            }
            self.asks.insert(id, PendingAsk { entry: rec.into(), prompt: self.active_prompt.clone() });
            dirty = true;
        }
        dirty |= self.apply_out_handshake(seq, payload, handshake);
        (dirty, resolved_ask)
    }

    fn apply_out_handshake(&mut self, seq: u64, payload: &Json, handshake: Handshake) -> bool {
        if handshake == Handshake::FirstInit || (handshake == Handshake::Reply && !self.in_turn) {
            if handshake == Handshake::FirstInit { self.init = ClaudeInit::Seen; }
            if let Some(m) = handshake_model(payload) {
                self.model = Some(m);
            }
            if self.state == HostState::Starting {
                self.state = HostState::Idle;
                return true;
            }
            return false;
        }
        if handshake == Handshake::LaterInit && let Some(m) = handshake_model(payload) {
            self.model = Some(m);
            return false;
        }
        if !self.in_turn
            && is_handshake_error(payload)
            && let Some(msg) = payload.get("error").and_then(rpc_error_message)
        {
            self.failed = Some(msg);
            self.state = HostState::Unstarted;
            self.done_seq = seq;
            return true;
        }
        false
    }

    fn apply_exit(&mut self, rec: &RingRecord<'_>) -> bool {
        let code = parse_field(rec.text, "exit")
            .and_then(|v| v.as_i64())
            .and_then(|c| i32::try_from(c).ok());
        self.exit_code = code;
        self.state = HostState::Exited;
        // Even after a refusal, losing the run before its final result cuts the turn short.
        if self.in_turn {
            self.handover = self.handover.after(HandoverEvent::LostRun);
            self.in_turn = false;
        }
        self.active_prompt = None;
        self.superseded_prompts.clear();
        self.asks.clear();
        self.attention.clear();
        if let Some(c) = code
            && c != 0
            && self.failed.is_none()
        {
            self.failed = Some(format!("exited {c}"));
        }
        true
    }

    fn begin_turn(&mut self, seq: u64) {
        self.last_turn_seq = Some(seq);
        self.in_turn = true;
        self.failed = None;
        self.plan_offer = None;
        self.state = if self.attention.is_empty() { HostState::Running } else { HostState::Ask };
    }

    fn finish_turn(&mut self, seq: u64, payload: &Json) {
        self.done_seq = seq;
        self.in_turn = false;
        self.handover = self.handover.after(HandoverEvent::End(classify::turn_cut(payload)));
        self.turns = self.turns.saturating_add(1);
        if let Some(reason) = result_error(payload) {
            self.failed = Some(reason);
        }
        self.init = ClaudeInit::Seen;
        self.state = if self.attention.is_empty() { HostState::Idle } else { HostState::Ask };
    }

    fn resolve_ask(&mut self, id: &str) -> Option<RingEntry> {
        let removed = self.asks.remove(id)?;
        self.clear_attention(id);
        Some(removed.entry)
    }

    fn clear_attention(&mut self, id: &str) {
        self.attention.remove(id);
        self.refresh_attention();
    }

    fn refresh_attention(&mut self) {
        if self.attention.is_empty() && self.state == HostState::Ask {
            self.state = if self.in_turn { HostState::Running } else { HostState::Idle };
        }
    }

    fn ask_entries(&self) -> impl Iterator<Item = &RingEntry> {
        self.asks.values().map(|ask| &ask.entry)
    }

    fn json(&self, updated: f64) -> Json {
        let asks_bytes: usize = self.ask_entries().map(|entry| entry.text.len()).sum();
        let mut status = json!({
            "harness": self.harness,
            "hostRun": self.host_run,
            "state": self.state.as_str(),
            "seq": self.seq,
            "seqReserved": self.seq_reserved,
            "turnSeq": self.last_turn_seq,
            "lastTurnCut": self.handover == Handover::Cut,
            "doneSeq": self.done_seq,
            "turns": self.turns,
            "attention": self.attention.len(),
            "asksBytes": asks_bytes,
            "failed": self.failed,
            "planOffer": self.plan_offer,
            "exitCode": self.exit_code,
            "lastRequest": self.last_request,
            "updated": updated,
        });
        if let Some(model) = &self.model {
            status["model"] = json!(model);
        }
        status
    }
}

pub struct RingStore {
    status: StatusTracker,
    log_path: Option<PathBuf>,
    verified_log_offset: u64,
    seen_uuids: HashMap<String, u64>,
    handshake: Vec<RingEntry>,
    turns: VecDeque<RingTurn>,
    last_finished: Option<RingTurn>,
    pending_tasks: VecDeque<RingEntry>,
    pending_notes: VecDeque<RingEntry>,
    native_selections: VecDeque<Json>,
    settings: [Option<RingEntry>; 2],
    own_thread: OwnThread,
}

/// A borrowed host record. Only retained records need an owned copy.
pub struct RingRecord<'a> {
    pub seq: u64,
    pub kind: &'a str,
    pub text: &'a str,
}

impl From<&RingRecord<'_>> for RingEntry {
    fn from(record: &RingRecord<'_>) -> Self {
        Self { seq: record.seq, text: record.text.to_owned() }
    }
}

impl RingStore {
    /// A ring numbering on from BASE, exactly: `initial_seq` for a `--ring`
    /// host, the journal's last seq for a journal's hot tail; its prompts'
    /// request ids above `request_floor`, the journal's last.
    pub fn open_unwritten(dir: &Path, log_path: Option<PathBuf>, base: u64, request_floor: u64, harness: String, host_run: String) -> Self {
        let verified_log_offset = log::log_size(log_path.as_deref());
        let status = StatusTracker::new_unwritten(dir, base, request_floor, harness, host_run);
        Self {
            status,
            log_path,
            verified_log_offset,
            seen_uuids: HashMap::new(),
            handshake: Vec::new(),
            turns: VecDeque::new(),
            last_finished: None,
            pending_tasks: VecDeque::new(),
            pending_notes: VecDeque::new(),
            native_selections: VecDeque::new(),
            settings: [None, None],
            own_thread: OwnThread::default(),
        }
    }

    #[cfg(test)]
    pub fn open(
        dir: &Path,
        log_path: Option<PathBuf>,
        seq_floor: u64,
        harness: String,
        host_run: String,
    ) -> Result<Self, String> {
        let store = Self::open_unwritten(dir, log_path, initial_seq(dir, seq_floor)?, 0, harness, host_run);
        store.publish_status()?;
        Ok(store)
    }

    pub fn host_run(&self) -> &str {
        &self.status.host_run
    }

    pub fn session_dir(&self) -> &Path {
        &self.status.dir
    }

    pub fn publish_status(&self) -> Result<(), String> {
        let status = self.status.json(super::now());
        super::write_atomic(&self.status.dir.join("status.json"), &status.to_string())
    }

    pub const fn last_numbered(&self) -> u64 {
        self.status.seq
    }

    pub fn keep(&mut self, records: &[RingRecord<'_>]) -> Result<(), String> {
        let mut dirty = false;
        for rec in records {
            self.status.seq = self.status.seq.max(rec.seq);
            dirty |= self.apply(rec);
        }
        if self.status.seq >= self.status.seq_reserved {
            self.status.seq_reserved = self.status.seq.saturating_add(SEQ_RESERVE);
            dirty = true;
        }
        if dirty {
            self.publish_status()?;
        }
        Ok(())
    }

    fn active_turn(&self) -> Option<&RingTurn> {
        self.turns.back().filter(|t| !t.finished)
    }

    fn active_turn_mut(&mut self) -> Option<&mut RingTurn> {
        self.turns.back_mut().filter(|t| !t.finished)
    }

    fn active_turn_seq(&self) -> Option<u64> {
        self.active_turn().map(|turn| turn.start_seq)
    }

    /// Acknowledge attachment ID with the status at the end of replay (`ring` or `coldSummary`).
    pub fn ack_json(&self, id: u64, harness: bool, kind: &str) -> Json {
        let status = self.status.json(super::now());
        let mut ack = json!({
            "attached": id,
            kind: true,
            "state": self.status.state.as_str(),
            "seq": self.status.seq,
            "turnSeq": self.active_turn_seq(),
            "attention": status["attention"],
            "asksBytes": status["asksBytes"],
            "doneSeq": self.status.done_seq,
            "turns": self.status.turns,
            "lastTurnCut": status["lastTurnCut"],
            "lastRequest": self.status.last_request,
        });
        if harness {
            ack["hostRun"] = json!(self.host_run());
        } else {
            ack["notesOnly"] = json!(true);
        }
        ack
    }

    /// Return one atomic chat snapshot: `(RECORDS, META)`.
    ///
    /// `META.logEnd` is always an exact byte offset in `META.logPath` (never
    /// `null`/EOF): strictly before the oldest held turn, or the host's last
    /// verified complete newline offset when no turns are held.
    #[cfg(test)]
    pub fn chat_snapshot(&mut self) -> (Vec<String>, Json) {
        self.chat_snapshot_query(SnapshotQuery::Full { upto: None })
    }

    fn insert_entries<'a>(
        merged: &mut BTreeMap<u64, &'a str>,
        entries: impl IntoIterator<Item = &'a RingEntry>,
        from: u64,
    ) {
        for entry in entries {
            if entry.seq >= from {
                merged.insert(entry.seq, entry.text.as_str());
            }
        }
    }

    pub fn replay(&mut self, from: u64, each: impl FnMut(&str) -> bool) -> bool {
        self.refresh_log();
        let mut merged = BTreeMap::new();
        insert_slice(&mut merged, &self.handshake, from, None);
        let mut turns = self.last_finished.iter().chain(&self.turns);
        if from == 0 {
            // Cold attach needs just the most recent completed turn and the active turn.
            if let Some(done) = turns.rfind(|t| t.finished) {
                insert_slice(&mut merged, &done.records, 0, None);
            }
            if let Some(active) = self.active_turn() {
                insert_slice(&mut merged, &active.records, 0, None);
            }
        } else {
            for turn in turns {
                insert_slice(&mut merged, &turn.records, from, None);
            }
        }
        let retained = self.status.ask_entries()
            .chain(self.settings.iter().flatten())
            .chain(&self.pending_tasks)
            .chain(&self.pending_notes);
        Self::insert_entries(&mut merged, retained, from);
        merged.into_values().all(each)
    }
}

/// The JSON file NAME of the session in DIR, null for none.
pub(super) fn read_json(dir: &Path, name: &str) -> Json {
    std::fs::read_to_string(dir.join(name))
        .ok()
        .and_then(|text| serde_json::from_str(&text).ok())
        .unwrap_or_default()
}

pub fn initial_seq(dir: &Path, seq_floor: u64) -> Result<u64, String> {
    let previous = read_json(dir, "status.json");
    let seq = previous["seq"].as_u64().unwrap_or(0);
    let reserved = previous["seqReserved"].as_u64().unwrap_or(0);
    let (from_journal, _) = super::host_append::journal_tip(&dir.join("journal.jsonl"), seq)?;
    Ok(seq_floor.max(seq).max(reserved).max(from_journal))
}
