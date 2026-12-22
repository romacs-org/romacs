//! `romacs--agent-rows-ids`: the recorded sessions' ids, scanned for on the
//! rows worker, or a prefix's few matched in place where the turn cannot wait.
use super::{Fault, Leaf, Next, Out, Result, Scanned, Step, Value, gated, rows};
use rows::{IdQuery, Listed, Prefixes};
use std::path::PathBuf;

impl Leaf<'_> {
    /// List session ids under ROOT beginning with PREFIX, a string, a list or nil.
    pub(crate) fn agent_rows_ids(&mut self, root: Value, prefix: Value, unrecorded: bool) -> Next {
        gated()?;
        let root = self.file_name_path(root)?;
        let query = IdQuery { prefixes: self.agent_id_prefixes(prefix)?, unrecorded };
        if self.agent_scan_would_block() {
            return self.agent_ids_in_place(root, &query).map(Step::Done);
        }
        self.agent_rows_scan(&[], move |stop| {
            let listed = rows::list_ids(&root, &query, stop);
            Scanned::Ids(root, listed)
        })
    }

    fn agent_id_prefixes(&self, prefix: Value) -> Result<Option<Prefixes>> {
        if prefix == Value::NIL { return Ok(None); }
        let texts = match self.vm.list_values(prefix) {
            Ok(items) => items.into_iter().map(|item| self.string_text(item)).collect::<Result<_>>()?,
            Err(_) => vec![self.string_text(prefix)?],
        };
        Ok(Some(Prefixes::new(texts)))
    }

    /// Whether waiting here would hold up the editor: its host parks turns,
    /// and this one cannot. A batch process has no other turn to hold up.
    fn agent_scan_would_block(&self) -> bool {
        self.vm.host_parks() && !self.vm.isolate_has_parent()
            && !(self.vm.may_park() && self.vm.turn_blocks_at().is_none())
    }

    /// A prefix's sessions, from ROOT's names and a stat for each match; t
    /// for a query that is a scan's work: every session's stat, or a
    /// start's lookup, which can be made again.
    fn agent_ids_in_place(&mut self, root: PathBuf, query: &IdQuery) -> Out {
        if query.prefixes.is_none() || query.unrecorded { return Ok(Value::TRUE); }
        let known = self.vm.agent_logs.known.take().filter(|(of, _)| *of == root);
        let mut names = known.map(|(_, names)| names).unwrap_or_default();
        let ids = rows::recall_ids(&root, &mut names, query);
        self.vm.agent_logs.known = Some((root, names));
        Ok(self.agent_ids_list(&ids.map_err(|e| Fault::Error(format!("Agent rows: {e}")))?))
    }

    pub(super) fn agent_rows_ids_value(&mut self, root: PathBuf, listed: Listed) -> Value {
        self.vm.agent_logs.known = Some((root, listed.names));
        self.agent_ids_list(&listed.ids)
    }

    fn agent_ids_list(&mut self, ids: &[String]) -> Value {
        let ids: Vec<Value> = ids.iter().map(|id| self.string(id)).collect();
        self.vm.list_value(&ids)
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{corpus, resumed, text, vm};
    use romacs_core::{Step, TurnId, Woke};
    use std::path::Path;

    fn ask(root: &Path, prefix: &str) -> String { format!("(romacs--agent-rows-ids {root:?} {prefix})") }

    fn record(root: &Path, id: &str) {
        std::fs::create_dir_all(root.join(id)).unwrap();
        std::fs::write(root.join(id).join("manifest.json"), "{}").unwrap();
    }

    /// Sessions come and go while the scan is held. Its answer names each
    /// once, none removed, and one recorded since is found by the next.
    #[test]
    fn a_held_id_scan_parks_and_neither_repeats_nor_resurrects() {
        let tmp = tempfile::TempDir::new().unwrap();
        let held = tmp.path().join("held-ids");
        corpus(&held);
        let mut vm = vm();
        let turn = TurnId(1);
        let step = vm.run_turn(turn, &format!("(setq ids {})", ask(&held, "nil"))).unwrap();
        assert!(matches!(step, Step::Waiting(_)), "the scan parked its turn: {step:?}");
        assert_eq!(vm.run_turn(TurnId(2), "(setq peer (+ 1 2))").unwrap(), Step::Done);
        // Let the worker finish its listing and hold at the first name.
        std::thread::sleep(std::time::Duration::from_millis(100));
        record(&held, "bb000004");
        std::fs::remove_dir_all(held.join("bb000002")).unwrap();
        std::fs::write(tmp.path().join("release"), "").unwrap();
        resumed(&mut vm, turn, step);
        // The one recorded meanwhile is in the listing or not, by when it was read.
        let ids = text(&mut vm, "ids");
        assert!(ids == "(\"aa000001\" \"cc000003\")" || ids == "(\"aa000001\" \"bb000004\" \"cc000003\")", "{ids}");
        assert_eq!(text(&mut vm, &ask(&held, "\"bb\"")), "(\"bb000004\")");
        assert!(vm.agent_logs.scans.is_empty());
    }

    #[test]
    fn a_quit_gives_up_an_id_scan_and_frees_the_worker() {
        let tmp = tempfile::TempDir::new().unwrap();
        let (held, plain) = (tmp.path().join("held-ids"), tmp.path().join("plain"));
        corpus(&held);
        corpus(&plain);
        let mut vm = vm();
        let form = format!("(setq ids (condition-case nil {} (quit 'quit)))", ask(&held, "nil"));
        let step = vm.run_turn(TurnId(1), &form).unwrap();
        assert!(matches!(step, Step::Waiting(_)), "{step:?}");
        assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
        assert_eq!(text(&mut vm, "ids"), "quit");
        assert!(vm.agent_logs.scans.is_empty() && vm.agent_logs.known.is_none());
        assert_eq!(text(&mut vm, &ask(&plain, "\"cc\"")), "(\"cc000003\")", "the worker is free");
    }

    #[test]
    fn one_scan_answers_for_many_prefixes() {
        let tmp = tempfile::TempDir::new().unwrap();
        corpus(tmp.path());
        std::fs::create_dir(tmp.path().join("aa000009")).unwrap();
        let mut vm = vm();
        for (prefix, expected) in [
            ("'(\"aa\" \"cc00\" \"aa0\" \"zz\")", "(\"aa000001\" \"cc000003\")"),
            ("'(\"aa\") t", "(\"aa000001\" \"aa000009\")"),
            ("\"\"", "(\"aa000001\" \"bb000002\" \"cc000003\")"),
            ("\"aa000001-longer\"", "nil"),
            ("'(\"zz\")", "nil"),
        ] {
            assert_eq!(text(&mut vm, &ask(tmp.path(), prefix)), expected, "{prefix}");
        }
        assert_eq!(text(&mut vm, &format!("(condition-case nil {} (wrong-type-argument 'type))", ask(tmp.path(), "'(7)"))), "type");
    }

    /// A turn that cannot park still gets a prefix's sessions as they are,
    /// from the names alone: a scan of a held root would hold it.
    #[test]
    fn where_the_turn_cannot_park_a_prefix_is_answered_as_it_is_now() {
        let tmp = tempfile::TempDir::new().unwrap();
        let (root, other) = (tmp.path().join("held-root"), tmp.path().join("held-other"));
        corpus(&root);
        corpus(&other);
        let mut vm = vm();
        vm.set_host_parking(true);
        assert_eq!(text(&mut vm, &ask(&root, "\"aa\"")), "(\"aa000001\")", "nothing scanned yet");
        std::thread::sleep(std::time::Duration::from_millis(20));
        record(&root, "aa000004");
        std::fs::create_dir(root.join("aa000005")).unwrap();
        std::fs::remove_dir_all(root.join("bb000002")).unwrap();
        for (prefix, expected) in [
            ("\"aa\"", "(\"aa000001\" \"aa000004\")"), ("\"bb\"", "nil"),
            // A stat for every session, and a start's lookup, wait for a scan.
            ("nil", "t"), ("'(\"aa\") t", "t"),
        ] {
            assert_eq!(text(&mut vm, &ask(&root, prefix)), expected, "{prefix}");
        }
        assert_eq!(text(&mut vm, &ask(&other, "\"bb\"")), "(\"bb000002\")", "another root");
    }

    /// The outermost engine may still not park with a window configuration
    /// held (`turn_blocks_at`), as inside `save-window-excursion`.
    #[test]
    fn a_held_window_configuration_starts_no_scan() {
        let tmp = tempfile::TempDir::new().unwrap();
        let root = tmp.path().join("held-window");
        corpus(&root);
        let mut vm = vm();
        vm.set_host_parking(true);
        let form = format!("(progn (current-window-configuration) (setq ids {}))", ask(&root, "\"aa\""));
        assert_eq!(vm.run_turn(TurnId(1), &form).unwrap(), Step::Done);
        assert_eq!(text(&mut vm, "ids"), "(\"aa000001\")");
    }
}
