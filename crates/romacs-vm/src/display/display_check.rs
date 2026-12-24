//! The reuse check (`romacs-display-check`): each time a window's snapshot
//! is answered from its last one (`Vm::reuse_shown`), the window's text is
//! also built in full from the same state, and the two are compared: text,
//! face runs, start, point, stretches, images, wraps, prefixes, blocks and line
//! numbers. A
//! difference is an input the window's key (`ShownKey`) does not hold. It
//! is counted (`romacs--display-stats`, `check-mismatches`) and told once
//! per window and cause as a display diagnostic.
//!
//! Not checked: the bands, which reuse expands again; and what lays the
//! text out (tab width, line wrap, scroll, chrome, underline rules), which
//! reuse takes from the last snapshot on the key's word alone.
//!
//! The full build here is the one a snapshot makes, less what runs Lisp:
//! point visibility and fontification come before a window's text and
//! change the state it reads, so the check compares against the state as
//! it stands, which is also what the reused snapshot claims to show.
use super::ShownText;
use crate::{Result, Value, Vm};
use romacs_layout_input::{Extend, Face, FaceRun, WindowSnapshot};

/// What a reused snapshot and the full build can differ in, in the order
/// told; a cause's index is its bit in `DisplayState::check_told`.
const CAUSES: [&str; 14] = ["text", "raw bytes", "face runs", "line ends", "start", "point", "stretches", "images", "wraps", "line numbers", "prefixes", "full build", "blocks", "films"];
const NO_BUILD: usize = 11;
const COVERAGE: usize = CAUSES.len();

/// At most this much of a text or a list is quoted in a diagnostic.
const QUOTED: usize = 48;

/// TEXT from byte AT, QUOTED bytes at most, cut at character boundaries.
fn excerpt(text: &str, at: usize) -> &str {
    let from = text.floor_char_boundary(at);
    &text[from..text.floor_char_boundary(from + QUOTED)]
}

/// The first place lists A and B differ, with each one's item there.
fn first_difference<T: PartialEq + std::fmt::Debug>(a: &[T], b: &[T]) -> Option<String> {
    let at = a.iter().zip(b).position(|(a, b)| a != b).or((a.len() != b.len()).then_some(a.len().min(b.len())))?;
    let item = |list: &[T]| list.get(at).map_or_else(|| "nothing".into(), |item| {
        let mut text = format!("{item:?}");
        text.truncate(text.floor_char_boundary(4 * QUOTED));
        text
    });
    Some(format!("item {at} of {} and {}: reused {}, rebuilt {}", a.len(), b.len(), item(a), item(b)))
}

/// Face runs as the faces they paint in: a handle means its table's face.
fn painted<'a>(runs: &'a [FaceRun], faces: &'a [Face]) -> Vec<(std::ops::Range<usize>, Option<&'a Face>)> {
    runs.iter().map(|run| (run.bytes.clone(), faces.get(run.face.0 as usize))).collect()
}

fn extended<'a>(extends: &'a [Extend], faces: &'a [Face]) -> Vec<(usize, Option<&'a Face>)> {
    extends.iter().map(|extend| (extend.byte, faces.get(extend.face.0 as usize))).collect()
}

/// How REBUILT, a window's text built in full with the faces FACES, differs
/// from REUSED, the snapshot reuse answered: each cause's index in CAUSES
/// with where the two part.
fn differences(reused: &WindowSnapshot, rebuilt: &ShownText, faces: &[Face]) -> Vec<(usize, String)> {
    let (old, new) = (&reused.text, &rebuilt.text);
    let mut out = vec![];
    if old.utf8 != new.utf8 {
        let at = old.utf8.bytes().zip(new.utf8.bytes()).position(|(a, b)| a != b).unwrap_or(old.utf8.len().min(new.utf8.len()));
        out.push((0, format!("display byte {at} of {} and {}: reused {:?}, rebuilt {:?}", old.utf8.len(), new.utf8.len(), excerpt(&old.utf8, at), excerpt(&new.utf8, at))));
    }
    let listed = [
        (1, first_difference(&old.raw, &new.raw)),
        (2, first_difference(&painted(&old.face_runs, &reused.faces), &painted(&new.face_runs, faces))),
        (3, first_difference(&extended(&old.extends, &reused.faces), &extended(&new.extends, faces))),
        (4, (reused.start_byte != rebuilt.start_byte).then(|| format!("reused {}, rebuilt {}", reused.start_byte, rebuilt.start_byte))),
        (5, (reused.point_byte != rebuilt.point_byte).then(|| format!("reused {}, rebuilt {}", reused.point_byte, rebuilt.point_byte))),
        (6, first_difference(&reused.stretches, &rebuilt.stretches)),
        (7, first_difference(&reused.images, &rebuilt.images)),
        (8, first_difference(&reused.wrap_flips, &rebuilt.wrap_flips)),
        (10, first_difference(&reused.prefixes, &rebuilt.prefixes)),
        (12, first_difference(&reused.blocks, &rebuilt.blocks)),
        (13, first_difference(&reused.films, &rebuilt.films)),
        (9, (reused.line_numbers != rebuilt.line_numbers).then(|| format!("reused {:?}, rebuilt {:?}", reused.line_numbers, rebuilt.line_numbers))),
    ];
    out.extend(listed.into_iter().filter_map(|(cause, detail)| detail.map(|detail| (cause, detail))));
    out
}

impl super::DisplayState {
    /// Count every mismatch, but only report each cause once per window.
    fn new_mismatches(&mut self, id: u64, mut found: Vec<(usize, String)>) -> Vec<(usize, String)> {
        if found.is_empty() { return found; }
        self.stats.mismatches += 1;
        let told = self.check_told.entry(id).or_default();
        found.retain(|(cause, _)| {
            let bit = 1 << cause;
            let new = *told & bit == 0;
            *told |= bit;
            new
        });
        found
    }
}

impl Vm {
    /// Whether `romacs-display-check` is on: its value outside any buffer.
    pub(super) fn display_check(&mut self) -> bool {
        let slot = self.known_slot(crate::known::Known::DisplayCheck);
        !matches!(self.var(slot), Value::NIL | Value::UNBOUND)
    }
    /// Under `romacs-display-check`, compare REUSED, the snapshot reuse
    /// answered for WINDOW at HEIGHT, with the window's text built in full
    /// now: a difference is counted, and each cause told once per window.
    /// Runs no Lisp, and leaves what the window last showed as recorded;
    /// the build may add the faces it merges to the window's table, as any
    /// build does.
    pub(super) fn check_reuse(&mut self, window: Value, height: u32, reused: &WindowSnapshot) -> Result<()> {
        if !self.display_check() { return Ok(()); }
        let found = match self.full_text(window, reused.id, height) {
            Ok(rebuilt) => differences(reused, &rebuilt, &rebuilt.faces.published(self.face_table(&rebuilt.table))),
            Err(error) if error == romacs_layout_input::cancel::STOPPED => return Err(error),
            Err(error) => vec![(NO_BUILD, error)],
        };
        let news = self.display_state.new_mismatches(reused.id, found);
        if news.is_empty() { return Ok(()); }
        let place = self.check_place(window);
        for (cause, detail) in news {
            self.display_diagnostic(format!("display-check: window {} {place}: {}: {detail}", reused.id, CAUSES[cause]));
        }
        Ok(())
    }
    /// WINDOW's text as a full snapshot publishes it, converted afresh:
    /// the mini-window's with its overlay strings.
    fn full_text(&mut self, window: Value, id: u64, height: u32) -> Result<ShownText> {
        let w = self.window(window)?;
        let (buffer, mini) = (w.buffer, w.mini);
        // A cut stays at its published byte. A snapshot through ZV
        // claims to show the whole tail, including any missed append.
        // Check clamps this limit to the current accessible end.
        let old = &self.display_state.shown[&id];
        let limit = if old.at_zv { usize::MAX } else { old.source_end };
        let check = super::shown_text::QuerySize::Check(limit, None);
        let mut shown = self.with_window_buffer(window, |vm, _| vm.window_text_in(window, height, None, false, None, check))?;
        if mini && !shown.has_segments() { self.splice_mini_window(window, buffer, &mut shown)?; }
        Ok(shown)
    }
    /// Independently check the rows the host actually laid out. A
    /// synthetic empty row at a cut is not part of the published buffer.
    pub(crate) fn check_painted_rows(&mut self, ends: &[crate::WindowEnd]) {
        if !self.display_check() { return; }
        for end in ends {
            let Some(shown) = self.display_state.shown.get(&end.id) else { continue };
            if shown.mini || shown.at_zv || end.body_height <= 0.0 { continue; }
            let bottom = end.rows.iter().rev().find(|row| row.start < shown.len).map_or(0.0, |row| row.y + row.height);
            if bottom < end.body_height {
                let detail = format!("painted {bottom} of {} pixels before buffer end", end.body_height);
                for (_, message) in self.display_state.new_mismatches(end.id, vec![(COVERAGE, detail)]) {
                    self.display_diagnostic(format!("display-check: window {}: {message}", end.id));
                }
            }
        }
    }
    /// What a diagnostic says of WINDOW besides its id: its buffer, and
    /// the counters a key holds for it, to look for the input that moved
    /// beside them.
    fn check_place(&mut self, window: Value) -> String {
        let Ok(w) = self.window(window) else { return "(deleted)".into() };
        let (buffer, start) = (w.buffer, w.start);
        let state = self.buffer_state(buffer).ok();
        let name = state.and_then(|state| state.name.clone()).unwrap_or_default();
        let modiff = state.map_or(0, |state| state.modiff);
        let start = self.marker_position_value(start).ok().and_then(Value::integer_value).unwrap_or(0);
        let point = self.window_point_value(window).ok().and_then(Value::integer_value).unwrap_or(0);
        // The buffer's own overlay revision, as the window's key reads it.
        let overlays = self.overlay_store(buffer).map_or(0, |store| store.overlay_revision);
        format!("of {name:?} (start {start}, point {point}, modiff {modiff}, overlays {overlays}, collections {})",
            self.gc.stats.collections)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A frame whose window shows three lines, snapshot once, the check
    /// set to CHECK where given.
    fn shown(check: Option<&str>) -> (Vm, u64) {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 280, 20, 10).unwrap();
        if let Some(value) = check { vm.eval_source(&format!("(setq romacs-display-check {value})")).unwrap(); }
        vm.eval_source("(progn (insert \"one\\ntwo\\nthree\\n\") (goto-char 1))").unwrap();
        vm.frame_snapshot(800, 280).unwrap();
        let id = vm.selected_window_id().unwrap();
        (vm, id)
    }
    fn count(vm: &mut Vm, name: &str) -> u64 {
        vm.eval_source(&format!("(cdr (assq '{name} (romacs--display-stats)))")).unwrap().display().unwrap().parse().unwrap()
    }
    /// Record the selected window's key as it is now for its last snapshot:
    /// what a key that missed the input changed since would amount to.
    fn forge_key(vm: &mut Vm, id: u64) {
        let window = vm.selected_window_value().unwrap();
        let (width, height) = vm.window_body_size(window).unwrap();
        let key = vm.shown_key(window, width, height).unwrap();
        vm.display_state.shown.get_mut(&id).unwrap().key = key;
    }

    #[test]
    fn a_right_reuse_passes_the_check() {
        let (mut vm, _) = shown(Some("t"));
        vm.frame_snapshot(800, 280).unwrap();
        assert!(count(&mut vm, "windows-reused") >= 1, "the second snapshot reuses");
        assert_eq!(count(&mut vm, "check-mismatches"), 0);
        assert_eq!(vm.take_display_diagnostics(), Vec::<String>::new());
    }

    #[test]
    fn a_stale_reuse_is_counted_and_each_cause_told_once() {
        let (mut vm, id) = shown(Some("t"));
        vm.eval_source("(save-excursion (goto-char (point-max)) (insert \"four\\n\"))").unwrap();
        forge_key(&mut vm, id);
        let stale = vm.frame_snapshot(800, 280).unwrap();
        assert!(!stale.windows[0].snapshot.text.utf8.contains("four"), "the reuse is stale");
        assert_eq!(count(&mut vm, "check-mismatches"), 1);
        let told = vm.take_display_diagnostics();
        // The stale text is shorter, and so is the run of its face.
        assert_eq!(told.len(), 2, "{told:?}");
        assert!(told[0].starts_with(&format!("display-check: window {id} of \"*scratch*\" (start 1, point 1, modiff ")), "{told:?}");
        assert!(told[0].contains("): text: display byte 14 of 14 and 19: reused \"\", rebuilt \"four\\n\""), "{told:?}");
        assert!(told[1].contains("): face runs: item 0 of 1 and 1: reused (0..14, Some("), "{told:?}");
        // The same staleness again: counted, not told again.
        vm.frame_snapshot(800, 280).unwrap();
        assert_eq!(count(&mut vm, "check-mismatches"), 2);
        assert_eq!(vm.take_display_diagnostics(), Vec::<String>::new());
        // A stretch the key missed is another cause, told beside the known ones.
        vm.eval_source("(put-text-property 1 2 'display '(space :width 3))").unwrap();
        forge_key(&mut vm, id);
        vm.frame_snapshot(800, 280).unwrap();
        let told = vm.take_display_diagnostics();
        assert!(told.iter().any(|line| line.contains("): stretches: item 0 of 0 and 1: reused nothing, rebuilt Stretch")), "{told:?}");
        assert!(!told.iter().any(|line| line.contains("): text: ") || line.contains("): face runs: ")), "{told:?}");
    }

    #[test]
    fn the_check_is_off_unless_set() {
        for check in [None, Some("nil")] {
            let (mut vm, id) = shown(check);
            vm.eval_source("(save-excursion (goto-char (point-max)) (insert \"four\\n\"))").unwrap();
            forge_key(&mut vm, id);
            vm.frame_snapshot(800, 280).unwrap();
            assert_eq!(count(&mut vm, "check-mismatches"), 0, "{check:?}");
            assert_eq!(vm.take_display_diagnostics(), Vec::<String>::new(), "{check:?}");
        }
    }

    #[test]
    fn differences_name_where_two_lists_part() {
        assert_eq!(first_difference(&[1, 2], &[1, 2]), None);
        assert_eq!(first_difference(&[1, 2], &[1, 3]).unwrap(), "item 1 of 2 and 2: reused 2, rebuilt 3");
        assert_eq!(first_difference(&[1], &[1, 3]).unwrap(), "item 1 of 1 and 2: reused nothing, rebuilt 3");
        assert_eq!(excerpt("aΩb", 2), "Ωb");
        let long = format!("{}Ω", "x".repeat(4 * QUOTED - 2));
        let detail = first_difference(&[long], &[]).unwrap();
        assert!(detail.ends_with("x, rebuilt nothing"), "{detail}");
    }

    struct CancellableHost;
    impl crate::LayoutHost for CancellableHost {
        fn measure(&mut self, input: &romacs_layout_input::MeasureInput, _: &dyn romacs_layout_input::Columns) -> Result<romacs_layout_input::Measured> {
            romacs_layout_input::cancel::check()?;
            let n = input.text.utf8.chars().count();
            let faces = input.faces.len();
            Ok(romacs_layout_input::Measured {
                glyphs: vec![(8, 16); n],
                face_heights: vec![16; faces],
                ascents: vec![12; n],
                face_ascents: vec![12; faces],
                fallback: vec![false; n],
            })
        }
        fn lay_out(&mut self, _: &romacs_layout_input::FrameSnapshot, _: &dyn romacs_layout_input::Columns) -> Result<Vec<crate::WindowEnd>> {
            romacs_layout_input::cancel::check()?;
            Ok(vec![])
        }
        fn query(&mut self, _: &dyn romacs_layout_input::TextView, _: &romacs_layout_input::WindowCtx<'_>, _: &dyn romacs_layout_input::Columns, query: romacs_layout_input::Query) -> Result<romacs_layout_input::Reply> {
            match query {
                romacs_layout_input::Query::JustVisible { start, pos, .. } => Ok(romacs_layout_input::Reply::JustVisible(romacs_layout_input::Visibility { start, point: pos, clear_vscroll: false })),
                romacs_layout_input::Query::Project { .. } => Ok(romacs_layout_input::Reply::Projection(None)),
                _ => Err("unused".into()),
            }
        }
    }

    /// A buffer with both a C1 control (`\u{85}`, shown as `\205`) and a
    /// glyphless character (`\u{200b}`, measured through `LayoutHost::measure`).
    fn glyphless_vm() -> Vm {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 280, 20, 10).unwrap();
        vm.set_layout_host(Some(Box::new(CancellableHost)));
        vm.eval_source(r#"(progn
            (setq romacs-display-check t)
            (put 'glyphless-char-display 'char-table-extra-slots 1)
            (let ((tbl (make-char-table 'glyphless-char-display)))
              (set-char-table-range tbl #x200b 'hex-code)
              (setq glyphless-char-display tbl))
            (insert "a\u0085b\u200bc\n")
            (goto-char 1))"#).unwrap();
        vm
    }

    #[test]
    fn cancelled_line_number_measurement_does_not_report_stale_reuse() {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 280, 20, 10).unwrap();
        vm.set_layout_host(Some(Box::new(CancellableHost)));
        vm.display_apply_layout(&[]).unwrap();
        vm.eval_source(r#"(progn
            (setq romacs-display-check t display-line-numbers 'relative)
            (insert "one\ntwo\nthree\nfour\n")
            (goto-char 9))"#).unwrap();
        let first = vm.frame_snapshot(800, 280).unwrap();
        let numbers = &first.windows[0].snapshot.line_numbers;
        assert!(numbers.is_some());
        let stopped = romacs_layout_input::cancel::with_probe(|| true, || vm.frame_snapshot(800, 280));
        assert_eq!(stopped.unwrap_err(), romacs_layout_input::cancel::STOPPED);
        assert!(count(&mut vm, "windows-reused") > 0);
        let retry = vm.frame_snapshot(800, 280).unwrap();
        assert_eq!(&retry.windows[0].snapshot.line_numbers, numbers);
        assert_eq!(count(&mut vm, "check-mismatches"), 0);
        assert!(vm.take_display_diagnostics().is_empty());
    }

    #[test]
    fn cancelled_layout_during_reuse_check_stops_without_stale_mismatch() {
        let mut vm = glyphless_vm();
        let first = romacs_layout_input::cancel::with_probe(|| false, || vm.frame_snapshot(800, 280)).unwrap();
        assert!(first.windows[0].snapshot.text.utf8.contains("\\205"), "{:?}", first.windows[0].snapshot.text.utf8);
        assert!(!first.windows[0].snapshot.stretches.is_empty());
        let stopped = romacs_layout_input::cancel::with_probe(|| true, || vm.frame_snapshot(800, 280));
        assert_eq!(stopped.unwrap_err(), romacs_layout_input::cancel::STOPPED);
        assert_eq!(count(&mut vm, "check-mismatches"), 0);
        assert_eq!(vm.take_display_diagnostics(), Vec::<String>::new());
        // The next uncancelled redisplay reuses cleanly and matches.
        let retry = romacs_layout_input::cancel::with_probe(|| false, || vm.frame_snapshot(800, 280)).unwrap();
        assert!(retry.windows[0].snapshot.text.utf8.contains("\\205"));
        assert_eq!(count(&mut vm, "check-mismatches"), 0);
        assert_eq!(vm.take_display_diagnostics(), Vec::<String>::new());
    }

    #[test]
    fn cancelled_layout_during_full_build_stops_instead_of_plain_fallback() {
        let mut vm = glyphless_vm();
        let stopped = romacs_layout_input::cancel::with_probe(|| true, || vm.frame_snapshot(800, 280));
        assert_eq!(stopped.unwrap_err(), romacs_layout_input::cancel::STOPPED);
        let built = romacs_layout_input::cancel::with_probe(|| false, || vm.frame_snapshot(800, 280)).unwrap();
        assert!(built.windows[0].snapshot.text.utf8.contains("\\205"), "{:?}", built.windows[0].snapshot.text.utf8);
        assert!(!built.windows[0].snapshot.stretches.is_empty());
    }
}
