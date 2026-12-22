//! Match retained turns to complete lines in the harness log.

use super::{RingStore, RingTurn, parse_field, push_pending};
use serde_json::{Value as Json, json};
use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

pub(super) fn log_size(path: Option<&Path>) -> u64 {
    path.and_then(|p| std::fs::metadata(p).ok()).map_or(0, |m| m.len())
}

fn log_line_uuid(line: &[u8]) -> Option<String> {
    let has_uuid = line.windows(6).any(|w| w == b"\"uuid\"");
    let has_turn = !has_uuid && line.windows(9).any(|w| w == b"\"turn_id\"");
    if !has_uuid && !has_turn {
        return None;
    }
    let doc: Json = serde_json::from_slice(line).ok()?;
    match doc.get("type").and_then(Json::as_str)? {
        "user" | "assistant" => doc.get("uuid").and_then(Json::as_str).map(ToOwned::to_owned),
        "event_msg" => {
            let payload = doc.get("payload")?.as_object()?;
            let tid = payload.get("turn_id").and_then(Json::as_str)?;
            match payload.get("type").and_then(Json::as_str)? {
                "task_started" => Some(format!("codex:start:{tid}")),
                "task_complete" | "turn_aborted" => Some(format!("codex:done:{tid}")),
                _ => None,
            }
        }
        _ => None,
    }
}

impl RingTurn {
    // Claude pages carry the prompt UUID. Only archive notes once their
    // turn leaves chat replay and its prompt joins the native prefix.
    fn archive_selections(&self, selections: &mut VecDeque<Json>) {
        let Some(uuid) = &self.start_uuid else { return };
        for entry in self.records.iter().take_while(|entry| entry.seq < self.start_seq) {
            if let Some(note) = parse_field(&entry.text, "note")
                && note["type"] == "selection"
            {
                push_pending(selections, json!({"uuid": uuid, "note": note}));
            }
        }
    }

    fn is_evidenced(&self, next_start: Option<&str>, seen: &HashMap<String, u64>) -> bool {
        let offset = |id: &str| seen.get(id).copied();
        let floor = match self.start_uuid.as_deref() {
            Some(id) => {
                let Some(start) = offset(id) else { return false };
                start
            }
            None => self.start_log_offset.unwrap_or(0),
        };
        if self.end_uuid.as_deref().and_then(offset).is_some_and(|end| end >= floor) {
            return true;
        }
        // A known start must precede the next turn. A saved byte offset
        // can also be the first byte of that next turn.
        next_start.and_then(offset).is_some_and(|next| {
            next > floor || (next == floor && self.start_uuid.is_none())
        })
    }
}

impl RingStore {
    pub(super) fn set_log_path(&mut self, next: PathBuf) {
        if self.log_path.as_deref() != Some(next.as_path()) {
            self.verified_log_offset = if self.turns.is_empty() {
                log_size(Some(next.as_path()))
            } else {
                0
            };
            self.seen_uuids.clear();
            self.native_selections.clear();
            self.log_path = Some(next);
        }
    }

    pub(super) fn snapshot_boundary(&self) -> (u64, Option<String>) {
        let Some(front) = self.turns.front() else {
            return (self.unannounced_start().unwrap_or(self.verified_log_offset), None);
        };
        let offset = self
            .turns
            .iter()
            .filter_map(|t| match t.start_uuid.as_deref() {
                Some(u) => self.seen_uuids.get(u).copied(),
                None => t.start_log_offset,
            })
            .min()
            .unwrap_or(self.verified_log_offset);
        (offset, front.start_uuid.clone())
    }

    /// Where a running turn the log has begun, but the harness has not
    /// announced here yet, starts: its records are still to come.
    fn unannounced_start(&self) -> Option<u64> {
        let running = |id: &str| !self.seen_uuids.contains_key(&format!("codex:done:{id}"));
        self.seen_uuids
            .iter()
            .filter(|(id, _)| id.strip_prefix("codex:start:").is_some_and(running))
            .map(|(_, &offset)| offset)
            .min()
    }

    /// Scan before pruning so a turn is never dropped on a partial line.
    pub(super) fn refresh_log(&mut self) {
        self.sync_log_evidence();
        while let Some(front) = self.turns.front() {
            if !front.finished {
                break;
            }
            let next_start = self.turns.get(1).and_then(|t| t.start_uuid.as_deref());
            if self.log_path.is_some() {
                if !front.is_evidenced(next_start, &self.seen_uuids) {
                    break;
                }
                if self.status.harness == "claude" {
                    front.archive_selections(&mut self.native_selections);
                }
            }
            let ended = front.end_uuid.as_deref().and_then(|id| self.seen_uuids.get(id).copied());
            self.last_finished = self.turns.pop_front();
            if self.turns.is_empty() {
                // The scan may have read the start of a turn not begun here yet.
                self.seen_uuids.retain(|_, offset| ended.is_some_and(|end| *offset > end));
            }
        }
    }

    /// Codex logs a turn's start before it announces the turn, and goes on
    /// to the next one unasked: its ids count while no turn is held. Claude
    /// logs a prompt only after its turn began here.
    fn tracks_log_ids(&self) -> bool {
        !self.turns.is_empty() || self.status.harness == "codex"
    }

    fn sync_log_evidence(&mut self) {
        let Some(path) = self.log_path.as_deref() else { return };
        let size = log_size(Some(path));
        if size < self.verified_log_offset {
            self.verified_log_offset = 0;
            self.seen_uuids.clear();
            self.native_selections.clear();
        }
        if size == self.verified_log_offset {
            return;
        }
        let Ok(mut file) = File::open(path) else { return };
        let mut buf = Vec::new();
        if file.seek(SeekFrom::Start(self.verified_log_offset)).is_err()
            || file.read_to_end(&mut buf).is_err()
        {
            return;
        }
        let Some(last) = buf.iter().rposition(|&b| b == b'\n') else { return };
        if self.tracks_log_ids() {
            let mut offset = self.verified_log_offset;
            for line in buf[..last].split(|&b| b == b'\n') {
                if let Some(uuid) = log_line_uuid(line) {
                    self.seen_uuids.entry(uuid).or_insert(offset);
                }
                offset += (line.len() + 1) as u64;
            }
        }
        self.verified_log_offset += (last + 1) as u64;
    }
}
