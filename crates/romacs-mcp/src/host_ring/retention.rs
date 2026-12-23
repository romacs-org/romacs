//! Retain records for replay as the harness and editor exchange them.

use super::classify::{
    Handshake, handshake_out, is_claude_task_event, is_handshake_error, is_input_turn_start, is_turn_end,
    output, parse_field, rpc_id_prefix,
};
use super::snapshot::push_entry;
use super::{ClaudeInit, HANDSHAKE_CAP, RingRecord, RingStore, RingTurn, push_pending};
use serde_json::Value as Json;
use std::path::PathBuf;

impl RingStore {
    pub(super) fn apply(&mut self, rec: &RingRecord<'_>) -> bool {
        match rec.kind {
            "note" => self.apply_note(rec),
            "in" => self.apply_in(rec),
            "written" => {
                self.push_turn(rec);
                false
            }
            "out" => self.apply_out(rec),
            "exit" => self.apply_exit(rec),
            _ => false,
        }
    }

    fn apply_note(&mut self, rec: &RingRecord<'_>) -> bool {
        let Some(note) = parse_field(rec.text, "note") else {
            self.push_turn(rec);
            return false;
        };
        self.own_thread.note_renewed(&note);
        let dirty = self.status.apply_note(&note);
        match note.get("type").and_then(Json::as_str) {
            Some("run") => self.push_handshake(rec),
            Some("log") if let Some(path) = note.get("path").and_then(Json::as_str)
                && !path.is_empty() => self.set_log_path(PathBuf::from(path)),
            _ if self.active_turn().is_none() => push_pending(&mut self.pending_notes, rec),
            _ => self.push_turn(rec),
        }
        dirty
    }

    fn apply_in(&mut self, rec: &RingRecord<'_>) -> bool {
        let mut dirty = false;
        let mut resolved_ask = None;
        let mut user_input = false;
        let mut steer_id = None;
        if let Some(payload) = parse_field(rec.text, "in") {
            self.own_thread.note_input(&payload);
            let (d, ask) = self.status.apply_in(rec.seq, &payload);
            dirty = d;
            resolved_ask = ask;
            let is_steer = payload.get("method").and_then(Json::as_str) == Some("turn/steer");
            if is_steer {
                steer_id = payload.get("id").and_then(Json::as_str).map(ToOwned::to_owned);
            }
            user_input = is_input_turn_start(&payload) || is_steer;
            if self.active_turn().is_none() && self.status.in_turn {
                let uuid = payload.get("uuid").and_then(Json::as_str).map(ToOwned::to_owned);
                self.begin_turn_ring(uuid);
            }
        }
        if let Some(active) = self.active_turn_mut() {
            if user_input {
                active.anchors.note_input(rec.seq);
            }
            if let Some(id) = steer_id {
                active.anchors.note_steer_request(id, rec.seq);
            }
            if let Some(ask) = resolved_ask {
                active.anchors.note_resolved_ask(rec.seq, ask);
            }
            self.push_turn(rec);
        } else {
            self.push_handshake(rec);
        }
        dirty
    }

    fn apply_out(&mut self, rec: &RingRecord<'_>) -> bool {
        let (payload, settings) = output(rec.text, !self.status.in_turn);
        for (slot, set) in self.settings.iter_mut().zip(settings) {
            if set {
                *slot = Some(rec.into());
            }
        }
        let Some(payload) = payload else {
            self.push_turn(rec);
            return false;
        };
        self.apply_out_payload(rec, &payload)
    }

    fn apply_out_payload(&mut self, rec: &RingRecord<'_>, payload: &Json) -> bool {
        let idle = !self.status.in_turn;
        let kind = payload.get("type").and_then(Json::as_str);
        self.own_thread.note_output(payload);
        // What a subagent asks waits on the session's user; its turns and
        // items are none of the session's.
        let others = self.own_thread.is_not_of(rec.text);
        let method = payload.get("method").and_then(Json::as_str)
            .filter(|&method| !others || method == "serverRequest/resolved");
        let end = is_turn_end(kind, method, payload, !idle);
        let handshake = handshake_out(kind, method, payload, idle, self.status.init == ClaudeInit::Seen);
        let pending = self.status.asks.len();
        let (dirty, resolved_ask) = if self.status.consume_agy_prompt_reply(payload) {
            (pending != self.status.asks.len(), None)
        } else if end {
            self.status.finish_turn(rec.seq, payload);
            (true, None)
        } else {
            self.status.apply_out(rec, kind, method, payload, handshake)
        };
        // A superseded reply is still part of the wire history, but it
        // cannot finish the active prompt.
        if end && !self.status.in_turn {
            if idle && self.active_turn().is_none() {
                self.begin_turn_ring(None);
            }
            self.finish_turn_ring(rec, method, payload);
        } else if let Some(ask) = resolved_ask {
            // Idle requests never entered the turn. Only warm clients need their
            // cancellations, in the bounded stream of records between turns.
            if (!idle || ask.seq <= self.status.done_seq)
                && let Some(turn) = self.turns.back_mut().or(self.last_finished.as_mut())
            {
                turn.anchors.note_resolved_ask(rec.seq, ask);
                push_entry(&mut turn.records, rec.into());
            } else {
                push_pending(&mut self.pending_notes, rec);
            }
        } else {
            self.track_turn(rec.seq, kind, method, payload);
            let startup = matches!(handshake, Handshake::FirstInit | Handshake::Reply)
                || (idle && (is_handshake_error(payload) || rpc_id_prefix(payload, "initialize:")));
            self.retain_output(rec, kind, payload, startup);
        }
        dirty
    }

    fn retain_output(&mut self, rec: &RingRecord<'_>, kind: Option<&str>, payload: &Json, startup: bool) {
        if startup {
            self.push_handshake(rec);
            if let Some(path) = payload.pointer("/result/thread/path").and_then(Json::as_str)
                && !path.is_empty()
            {
                self.set_log_path(PathBuf::from(path));
            }
        } else if !self.status.in_turn && is_claude_task_event(kind, payload) {
            push_pending(&mut self.pending_tasks, rec);
        } else {
            self.push_turn(rec);
        }
    }

    fn track_turn(&mut self, seq: u64, kind: Option<&str>, method: Option<&str>, payload: &Json) {
        let codex_start = (method == Some("turn/started"))
            .then(|| payload.pointer("/params/turn/id").and_then(Json::as_str))
            .flatten()
            .map(|tid| format!("codex:start:{tid}"));
        if let Some(active) = self.active_turn_mut() {
            if active.start_uuid.is_none() && codex_start.is_some() {
                active.start_uuid = codex_start;
            }
        } else if self.status.in_turn {
            self.begin_turn_ring(codex_start);
        }
        let Some(active) = self.active_turn_mut() else { return };
        if method == Some("turn/started") {
            active.anchors.note_turn_start(seq);
        } else if method == Some("item/completed") {
            if let Some(id) = payload.pointer("/params/item/id").and_then(Json::as_str) {
                active.anchors.note_item_end(id, seq);
                active.anchors.streams.note_codex_end(id, seq);
            }
            if payload.pointer("/params/item/type").and_then(Json::as_str) == Some("agentMessage") {
                active.anchors.note_completed_agent_message(seq);
            }
        } else if rpc_id_prefix(payload, "turn/steer:")
            && let Some(id) = payload.get("id").and_then(Json::as_str)
        {
            active.anchors.note_steer_reply(id, seq);
        }
        if matches!(kind, Some("assistant" | "user"))
            && let Some(uuid) = payload.get("uuid").and_then(Json::as_str)
        {
            active.end_uuid = Some(uuid.to_owned());
            active.anchors.note_claude_calls(seq, payload);
        } else if kind == Some("stream_event")
            && payload.pointer("/event/type").and_then(Json::as_str) == Some("message_start")
        {
            active.end_uuid = None;
            active.anchors.note_message_start(seq);
            active.anchors.streams.note_claude(seq, payload);
        }
        if (kind == Some("assistant") && payload.get("error").is_some_and(|v| !v.is_null()))
            || (kind == Some("system") && payload.get("status").and_then(Json::as_str) == Some("compacting"))
        {
            active.anchors.note_sticky(seq);
        }
    }

    fn apply_exit(&mut self, rec: &RingRecord<'_>) -> bool {
        self.turns.clear();
        self.last_finished = None;
        self.pending_tasks.clear();
        self.pending_notes.clear();
        self.native_selections.clear();
        self.seen_uuids.clear();
        self.status.apply_exit(rec)
    }

    fn begin_turn_ring(&mut self, start_uuid: Option<String>) {
        self.refresh_log();
        let start_log_offset = self.log_path.is_some().then_some(self.verified_log_offset);
        let mut turn = RingTurn::new(self.status.seq, start_uuid, start_log_offset);
        turn.records.extend(self.pending_tasks.drain(..));
        turn.records.extend(self.pending_notes.drain(..));
        turn.records.sort_unstable_by_key(|entry| entry.seq);
        self.turns.push_back(turn);
    }

    fn finish_turn_ring(&mut self, rec: &RingRecord<'_>, method: Option<&str>, payload: &Json) {
        if let Some(active) = self.active_turn_mut() {
            if method == Some("turn/completed")
                && let Some(tid) = payload.pointer("/params/turn/id").and_then(Json::as_str)
            {
                active.end_uuid = Some(format!("codex:done:{tid}"));
            }
            active.anchors.note_turn_end(rec.seq);
            push_entry(&mut active.records, rec.into());
            active.finished = true;
        }
        self.refresh_log();
    }

    fn push_handshake(&mut self, rec: &RingRecord<'_>) {
        if self.handshake.len() < HANDSHAKE_CAP {
            push_entry(&mut self.handshake, rec.into());
        }
    }

    fn push_turn(&mut self, rec: &RingRecord<'_>) {
        let others = self.own_thread.is_not_of(rec.text);
        if let Some(active) = self.active_turn_mut() {
            if !others {
                active.anchors.note_record(rec.seq, rec.text);
            }
            push_entry(&mut active.records, rec.into());
        }
    }
}
