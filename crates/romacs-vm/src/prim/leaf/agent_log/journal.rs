//! Journal scanners (`romacs_agent_log::journal`) exposed to Lisp via
//! `prims/agent_log.rs`. Whole-file turn counts run parked on a dedicated
//! worker pool; bounded positional scans run synchronously inside
//! `cx.quittable` with chunked `native_poll`.

use std::collections::HashSet;

use romacs_agent_log::journal::{self, AfterSeq, JournalErr};

use super::super::quit_poll::Steps;
use super::{Fault, Leaf, Next, Out, Result, Scanned, Step, Value, gated, number};

/// One worker for whole passes over a journal, which hold up no other look.
fn journal_counts() -> Result<&'static crate::worker_jobs::Pool> {
    static POOL: std::sync::OnceLock<Option<crate::worker_jobs::Pool>> = std::sync::OnceLock::new();
    POOL.get_or_init(|| crate::worker_jobs::Pool::new("agent-journals", 1))
        .as_ref()
        .ok_or_else(|| Fault::Error("Agent journal: could not start the worker".into()))
}

pub(super) fn journal_failed(error: &std::io::Error) -> Fault {
    Fault::Error(format!("Agent journal: {error}"))
}

fn opt_natnum(value: Value) -> Result<Option<u64>> {
    if value == Value::NIL {
        return Ok(None);
    }
    value
        .as_integer()
        .ok()
        .and_then(|n| u64::try_from(n).ok())
        .map(Some)
        .ok_or_else(|| Fault::Wrong("natnump", value))
}

fn opt_number(value: Option<u64>) -> Out {
    match value {
        Some(n) => number(n),
        None => Ok(Value::NIL),
    }
}

impl Leaf<'_> {
    fn journal_scan_fault(&mut self, err: JournalErr<Fault>) -> Fault {
        match err {
            JournalErr::Quit(quit) => quit,
            JournalErr::Io(error) if error.raw_os_error().is_some() => {
                self.file_errno("Opening input file", &error)
            }
            JournalErr::Io(error) => {
                let message = self.string("Opening input file");
                let text = self.string(&super::super::fileio::io_text(&error));
                let tail = self.cons(text, Value::NIL);
                let data = self.cons(message, tail);
                Fault::Signal(self.intern("file-error"), data)
            }
        }
    }

    /// The turns the `journal.jsonl` at `path` saw end up to seq `upto`,
    /// counted on a worker while the turn waits; nil where it cannot wait.
    pub(crate) fn agent_journal_turns(&mut self, path: Value, upto: i64) -> Next {
        gated()?;
        let path = self.file_name_path(path)?;
        if self.agent_wait_would_block() {
            return Ok(Step::Done(Value::NIL));
        }
        let upto = u64::try_from(upto).unwrap_or(0);
        let ticket = journal_counts()?.start(
            move |stop| Scanned::Turns(journal::count_turns(&path, upto, stop)),
            || Scanned::Failed,
        );
        self.job_park(ticket.map_err(|error| journal_failed(&error))?, &[])
    }

    /// Which of `ids` the journal at `path` names as inputs.
    pub(crate) fn agent_journal_inputs(&mut self, path: Value, ids: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let mut steps = Steps::default();
        let mut pending = HashSet::new();
        for id in self.list_elements(ids)? {
            if steps.tick() {
                self.native_poll()?;
            }
            pending.insert(self.string_text(id)?);
        }
        let (complete, matched) = journal::inputs(&path, pending, || self.native_poll())?;
        let mut result = Value::NIL;
        for id in matched {
            if steps.tick() {
                self.native_poll()?;
            }
            let value = self.string(&id);
            result = self.cons(value, result);
        }
        Ok(self.cons(Value::from_bool(complete), result))
    }

    /// JSON strings of `note` objects whose `type` equals `note_type` in `[from, end)`.
    pub(crate) fn agent_journal_notes(&mut self, path: Value, note_type: Value, from: Value, end: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let note_type = self.string_text(note_type)?;
        let from = opt_natnum(from)?.unwrap_or(0);
        let end = opt_natnum(end)?;
        let found = journal::notes(&path, &note_type, from, end, || self.native_poll())
            .map_err(|err| self.journal_scan_fault(err))?;
        let mut steps = Steps::default();
        let mut result = Value::NIL;
        for text in found.into_iter().rev() {
            if steps.tick() {
                self.native_poll()?;
            }
            let value = self.string(&text);
            result = self.cons(value, result);
        }
        Ok(result)
    }

    /// The integer `seq` of the first newline-terminated record in `path`, or nil.
    pub(crate) fn agent_journal_first_seq(&mut self, path: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        self.native_poll()?;
        let seq = journal::first_seq(&path)
            .map_err(|error| self.journal_scan_fault(JournalErr::Io(error)))?;
        opt_number(seq)
    }

    /// The integer `seq` of the last record before byte `end` in `path`, or nil.
    pub(crate) fn agent_journal_last_seq(&mut self, path: Value, end: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let end = opt_natnum(end)?;
        self.native_poll()?;
        let seq = journal::last_seq(&path, end)
            .map_err(|error| self.journal_scan_fault(JournalErr::Io(error)))?;
        opt_number(seq)
    }

    /// Byte offset after (or at, when `at` is non-nil) record `seq` in `path`.
    pub(crate) fn agent_journal_after_seq(&mut self, path: Value, seq: i64, limit: Value, at: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let Ok(seq) = u64::try_from(seq) else {
            return Ok(Value::NIL);
        };
        let limit = opt_natnum(limit)?;
        let found = journal::after_seq(&path, seq, limit, at != Value::NIL, || self.native_poll())
            .map_err(|err| self.journal_scan_fault(err))?;
        match found {
            AfterSeq::Offset(offset) => number(offset),
            AfterSeq::Beyond => Ok(self.intern("beyond")),
            AfterSeq::NotFound => Ok(Value::NIL),
        }
    }

    /// `(START . SEQ)` for the first whole line at or after byte `from` before `end`.
    pub(crate) fn agent_journal_line_at(&mut self, path: Value, from: i64, end: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let from = u64::try_from(from).unwrap_or(0);
        let end = opt_natnum(end)?;
        let found = journal::line_at(&path, from, end, || self.native_poll())
            .map_err(|err| self.journal_scan_fault(err))?;
        match found {
            Some((start, seq)) => {
                let start = number(start)?;
                let seq = opt_number(seq)?;
                Ok(self.cons(start, seq))
            }
            None => Ok(Value::NIL),
        }
    }

    /// `(AT . BEFORE)` for the first record with `seq >= target` in `path`.
    pub(crate) fn agent_journal_past_seq(&mut self, path: Value, seq: i64) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let target = u64::try_from(seq).unwrap_or(0);
        let (at, before) = journal::past_seq(&path, target, || self.native_poll())
            .map_err(|err| self.journal_scan_fault(err))?;
        let at = opt_number(at)?;
        let before = opt_number(before)?;
        Ok(self.cons(at, before))
    }

    /// Byte offset of the last `run` note in `[start, end)` within 60s of `started`.
    pub(crate) fn agent_journal_run_note_at(&mut self, path: Value, start: i64, end: i64, started: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let start = u64::try_from(start).unwrap_or(0);
        let end = u64::try_from(end).unwrap_or(0);
        let started = self.number_value(started).ok_or_else(|| Fault::Wrong("numberp", started))?;
        let found = journal::run_note_at(&path, start, end, started, || self.native_poll())
            .map_err(|err| self.journal_scan_fault(err))?;
        opt_number(found)
    }

    /// Whether `path` can be replayed cleanly from byte `at` without splitting an ACP steer.
    pub(crate) fn agent_journal_agy_cut_p(&mut self, path: Value, at: i64) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let at = u64::try_from(at).unwrap_or(0);
        let cut = journal::agy_cut_p(&path, at, || self.native_poll())
            .map_err(|err| self.journal_scan_fault(err))?;
        Ok(Value::from_bool(cut))
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{resumed, text, vm};
    use romacs_core::{Step, TurnId, Woke};

    /// A long journal is counted while other turns run, and a quit ends the
    /// wait; one that cannot be read is an error, never no turns.
    #[test]
    fn a_journal_s_turns_are_counted_while_other_turns_run() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal.jsonl");
        std::fs::write(&path, "{\"out\":{\"type\":\"result\"},\"seq\":1}\n".repeat(200_000)).unwrap();
        let mut vm = vm();
        let count = |name: &str| {
            format!("(setq {name} (condition-case nil (romacs--journal-turn-count {path:?} 1) (quit 'quit)))")
        };
        let quit = vm.run_turn(TurnId(1), &count("first")).unwrap();
        let step = vm.run_turn(TurnId(2), &count("second")).unwrap();
        assert!(matches!((&quit, &step), (Step::Waiting(_), Step::Waiting(_))), "both turns parked");
        assert_eq!(text(&mut vm, "(+ 1 1)"), "2", "another turn runs");
        assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
        resumed(&mut vm, TurnId(2), step);
        assert_eq!(text(&mut vm, "(list first second)"), "(quit 200000)");
        let missing = format!("(condition-case nil (romacs--journal-turn-count {:?} 1) (error 'failed))", dir.path().join("none"));
        let step = vm.run_turn(TurnId(3), &format!("(setq third {missing})")).unwrap();
        resumed(&mut vm, TurnId(3), step);
        assert_eq!(text(&mut vm, "third"), "failed");
    }

    #[test]
    fn journal_inputs_reports_partial_results_and_signals_argument_errors() -> crate::Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal.jsonl");
        std::fs::write(&path, b"{\"in\":{\"romacsQueued\":\"sent\"}}\ntorn").unwrap();
        let mut vm = crate::Vm::new();
        let path = serde_json::to_string(&path).unwrap();
        let query = format!(r#"(equal (romacs--journal-inputs {path} '("sent" "other" "sent")) '(nil "sent"))"#);
        assert!(vm.eval_source(&query)?.is_t());
        for args in ["nil nil", r#""" '("id" . 1)"#, r#""" '(42)"#] {
            let query = format!("(condition-case nil (romacs--journal-inputs {args}) (wrong-type-argument t))");
            assert!(vm.eval_source(&query)?.is_t(), "{args}");
        }
        Ok(())
    }

    #[test]
    fn journal_scanner_primitives_round_trip_and_signal_file_missing() -> crate::Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("journal.jsonl");
        let l1 = "{\"note\":{\"type\":\"run\"},\"seq\":1,\"t\":1000.0}\n";
        let l2 = "{\"note\":{\"type\":\"cwd\",\"cwd\":\"/tmp/x\"},\"seq\":2,\"t\":1001.0}\n";
        let l3 = "{\"in\":{\"id\":\"session/prompt:1\",\"method\":\"session/prompt\"},\"seq\":3,\"t\":1002.0}\n";
        let l4 = "{\"out\":{\"id\":\"session/prompt:1\",\"result\":{\"stopReason\":\"end_turn\"}},\"seq\":4,\"t\":1003.0}\n";
        let full = format!("{l1}{l2}{l3}{l4}");
        std::fs::write(&path, &full).unwrap();

        let mut vm = crate::Vm::new();
        let p = serde_json::to_string(&path).unwrap();
        let missing = serde_json::to_string(&dir.path().join("missing.jsonl")).unwrap();
        let o2 = l1.len();
        let o3 = o2 + l2.len();
        let o4 = o3 + l3.len();
        let end = full.len();

        assert_eq!(text(&mut vm, &format!("(romacs--journal-first-seq {p})")), "1");
        assert_eq!(text(&mut vm, &format!("(romacs--journal-last-seq {p})")), "4");
        assert_eq!(text(&mut vm, &format!("(romacs--journal-last-seq {p} {o3})")), "2");
        assert_eq!(text(&mut vm, &format!("(romacs--journal-last-seq {missing})")), "nil");
        assert_eq!(text(&mut vm, &format!("(romacs--journal-after-seq {p} 2)")), o3.to_string());
        assert_eq!(text(&mut vm, &format!("(romacs--journal-after-seq {p} 2 nil t)")), o2.to_string());
        assert_eq!(text(&mut vm, &format!("(romacs--journal-after-seq {p} 1 10)")), "beyond");
        assert_eq!(text(&mut vm, &format!("(romacs--journal-line-at {p} {o2})")), format!("({o2} . 2)"));
        assert_eq!(text(&mut vm, &format!("(romacs--journal-past-seq {p} 3)")), format!("({o3} . 2)"));
        assert_eq!(text(&mut vm, &format!("(romacs--journal-run-note-at {p} 0 {end} 1020.0)")), "0");
        assert_eq!(text(&mut vm, &format!("(romacs--journal-agy-cut-p {p} {end})")), "t");
        assert_eq!(text(&mut vm, &format!("(romacs--journal-agy-cut-p {p} {o4})")), "nil");
        assert_eq!(text(&mut vm, &format!("(romacs--journal-agy-cut-p {p} {o3})")), "t");
        assert_eq!(text(&mut vm, &format!("(length (romacs--journal-notes {p} \"cwd\"))")), "1");
        assert_eq!(
            text(&mut vm, &format!("(condition-case nil (romacs--journal-first-seq {missing}) (file-missing 'ok))")),
            "ok"
        );
        assert_eq!(
            text(&mut vm, &format!("(condition-case nil (romacs--journal-agy-cut-p {missing} 10) (file-missing 'ok))")),
            "ok"
        );
        Ok(())
    }
}
