//! Spell checking around frames. Before a frame, the answers that arrived
//! land on their texts (`Vm::land_spell`), and a text whose visible marks changed
//! paints again; after it, what each window shows unchecked goes to the
//! spell thread (`Vm::dispatch_spell`), whose answer wakes the loop. Paint
//! reads the marks over the shown bytes (`SpellPaint`). Nothing here waits:
//! a key never waits on a check.

use crate::coordinates::{ByteOffset, CharOffset};
use crate::spell::SpellText;
use crate::text::TextBody;
use crate::{Result, Value, Vm};
use std::ops::Range;

/// How far past a window's text a check reads to see its edge chunks whole.
const MARGIN: usize = 256;

/// The most characters of a window's spans one dispatch checks: more than
/// any window shows, so a window over one long logical line costs what it
/// can show.
const MOST: usize = 1 << 16;

/// Row conversion owns its marks. A layout query streams the same marks
/// over only the bytes the host asks about.
pub(crate) struct SpellPaint {
    marks: Vec<Range<usize>>,
    style: SpellStyle,
}

pub(crate) struct SpellStyle {
    face: Value,
    rules: SpellFaces,
}

struct SpellFaces {
    include: Vec<Value>,
    exclude: Vec<Value>,
}

impl SpellFaces {
    fn unrestricted(&self) -> bool { self.include.is_empty() && self.exclude.is_empty() }

    fn shows(&self, faces: &[Value]) -> bool {
        (self.include.is_empty() || faces.iter().any(|f| self.include.contains(f)))
            && !faces.iter().any(|f| self.exclude.contains(f))
    }
}

impl SpellStyle {
    fn layer(&self, faces: &[Value]) -> Option<Value> {
        self.rules.shows(faces).then_some(self.face)
    }

    pub(crate) fn over(&self, vm: &Vm, text: Option<Value>) -> Option<Value> {
        if self.rules.unrestricted() { return Some(self.face); }
        let face = text.unwrap_or(Value::NIL);
        if vm.cons_pair_if(face).is_some() { self.layer(&vm.face_symbols(face)) } else { self.layer(&[face]) }
    }
}

/// Seek once in character coordinates. Keep the full bounds of edge words.
pub(crate) fn spell_marks<'a>(text: &'a TextBody, spell: &'a SpellText, span: Range<usize>)
    -> Option<impl Iterator<Item = Range<usize>> + 'a> {
    let chars = |byte: usize| text.char_of_byte(ByteOffset(byte.min(text.len_bytes()))).ok().map(|c| c.0);
    let (start, end) = (chars(span.start)?, chars(span.end)?);
    Some(spell.errors_from(start).take_while(move |r| r.start < end).filter_map(move |r| {
        Some(text.byte_of_char(CharOffset(r.start)).ok()?.0..text.byte_of_char(CharOffset(r.end)).ok()?.0)
    }))
}

/// MARK is the first misspelling ending after AT. A property change may
/// show a previously hidden mark before its end.
pub(crate) fn spell_run(at: usize, mark: Option<&Range<usize>>, layer: impl FnOnce() -> Option<Value>) -> (Option<Value>, usize) {
    let Some(mark) = mark else { return (None, usize::MAX) };
    if at < mark.start { (None, mark.start) } else { (layer(), mark.end) }
}

impl SpellPaint {
    /// At byte AT, whose text face is FACES (its face symbols): whether it
    /// shows the spell face, and the next byte at which that can change.
    pub(crate) fn at(&self, at: usize, faces: &[Value]) -> (Option<Value>, usize) {
        let i = self.marks.partition_point(|r| r.end <= at);
        spell_run(at, self.marks.get(i), || self.style.layer(faces))
    }
}

impl Vm {
    /// Land the answers that arrived for texts shown in windows: whether a
    /// window must paint again.
    pub fn land_spell(&mut self) -> bool {
        let mut changed = false;
        for window in self.displayed_windows() {
            let Ok(buffer) = self.window(window).map(|w| w.buffer) else { continue };
            if self.land_buffer_spell(buffer) {
                self.spell_marks_changed(buffer);
                changed = true;
            }
        }
        changed
    }

    /// The dictionary problems new to the texts shown in windows, each text's
    /// once however many windows or indirect buffers show it. They are for
    /// the host to tell once `land_spell` is done with the texts.
    pub fn take_spell_notices(&mut self) -> Vec<String> {
        let buffers = self.displayed_windows().into_iter().filter_map(|window| self.window(window).ok().map(|w| w.buffer));
        buffers.filter_map(|buffer| self.spell_text(buffer)?.spell.borrow_mut().take_notice()).collect()
    }

    fn land_buffer_spell(&mut self, buffer: Value) -> bool {
        let Some(text) = self.spell_text(buffer) else { return false };
        if !text.spell.borrow().on() { return false; }
        // Indirect buffers share marks but can have different face rules.
        if text.base != Value::NIL || !text.indirect.is_empty() {
            return text.spell.borrow_mut().land();
        }
        let answer = match text.spell.borrow_mut().receive() {
            std::ops::ControlFlow::Break(changed) => return changed,
            std::ops::ControlFlow::Continue(answer) => answer,
        };
        let rules = self.spell_faces(buffer);
        let Some(text) = self.spell_text(buffer) else { return false };
        text.spell.borrow_mut().land_matching(&answer, |mark| {
            if rules.unrestricted() { return true; }
            self.spell_mark_face(text, mark).is_none_or(|face| rules.shows(&self.face_symbols(face)))
        })
    }

    /// Only a direct face spanning the entire mark proves what every
    /// window sees. Split runs, aliases and defaults leave paint to decide.
    fn spell_mark_face(&self, text: &crate::annotations::AnnotatedBuffer, mark: Range<usize>) -> Option<Value> {
        use crate::properties::{Key, Plist};
        let start = text.byte_of_char(CharOffset(mark.start)).ok()?.0;
        let end = text.byte_of_char(CharOffset(mark.end)).ok()?.0;
        let run = crate::store_val::StoreRunAt::new(text.store(), &self.store_pool, start, end);
        if run.end() < end { return None; }
        run.property(Key::FACE)
    }

    /// BUFFER's text, whose `spell` is its checking; a unibyte buffer's
    /// text is never checked.
    pub(crate) fn spell_text(&self, buffer: Value) -> Option<&crate::annotations::AnnotatedBuffer> {
        match self.object_if(buffer)? {
            crate::data::Object::Buffer(b) => Some(b),
            _ => None,
        }
    }

    /// The characters R of BUFFER's text, a placeholder as one letter.
    pub(crate) fn spell_read(&self, buffer: Value, r: Range<usize>) -> Result<Vec<char>> {
        #[cfg(test)]
        tests::READ.set(tests::READ.get() + r.len());
        let text = self.spell_text(buffer).ok_or("multibyte buffer required")?;
        let bytes = text.byte_of_char(CharOffset(r.start))?..text.byte_of_char(CharOffset(r.end))?;
        Ok(text.slice_standing_in(bytes, &crate::text::LETTER_STAND_INS)?.chars().collect())
    }

    /// BUFFER's marks changed: the windows of every buffer sharing its
    /// text (its base and the base's indirect buffers) convert their rows
    /// again, as for an overlay change, which no modification tick counts
    /// either.
    pub(crate) fn spell_marks_changed(&mut self, buffer: Value) {
        let base = self.spell_base(buffer);
        let indirect = self.spell_text(base).map(|b| b.indirect.clone()).unwrap_or_default();
        for buffer in std::iter::once(base).chain(indirect) {
            self.overlay_buffer_changed(buffer);
        }
    }

    /// Send to the spell thread what each shown window shows unchecked. A
    /// window that cannot be read (its text edited under the span its last
    /// frame showed) is left to its next frame: checking never stops the
    /// loop.
    pub fn dispatch_spell(&mut self) {
        let Some(wake) = self.process_jobs.wake() else { return };
        // The word being typed is the selected window's, in whichever
        // window shows its text.
        let typing = self.selected_window_value().ok().and_then(|w| {
            let base = self.spell_base(self.window(w).ok()?.buffer);
            Some((base, self.window_point_value(w).ok()?.integer_value()?))
        });
        for window in self.displayed_windows() {
            let Ok((id, buffer, mini)) = self.window(window).map(|w| (w.id, w.buffer, w.mini)) else { continue };
            if mini { continue; }
            let shown = self.display_state.published_spans(id);
            let base = self.spell_base(buffer);
            let point = typing.filter(|(b, _)| *b == base).map(|(_, p)| p);
            let _ = self.dispatch_window(buffer, shown, point, &wake);
        }
    }

    /// The buffer whose text BUFFER shows: its base, or itself.
    fn spell_base(&self, buffer: Value) -> Value {
        self.spell_text(buffer).map_or(buffer, |t| if t.base == Value::NIL { buffer } else { t.base })
    }

    /// An edit can leave just the visible fragment of a word checked.
    /// Find its hidden ends before asking for unchecked gaps. The planner
    /// still drops chunks cut by the outer limits of the read.
    fn spell_chunks(&self, buffer: Value, mut shown: Range<usize>, read: Range<usize>) -> Result<Range<usize>> {
        use crate::spell::words::chunk_bounds;
        if read.start < shown.start {
            let left = self.spell_read(buffer, read.start..shown.start + 1)?;
            shown.start = read.start + chunk_bounds(&left, left.len() - 1..left.len()).start;
        }
        if shown.end < read.end {
            let right = self.spell_read(buffer, shown.end - 1..read.end)?;
            shown.end = shown.end - 1 + chunk_bounds(&right, 0..1).end;
        }
        Ok(shown)
    }

    /// Send the unchecked chunks of BUFFER's bytes SHOWN (spans in order),
    /// less the word at POINT (a position) when given, as one check.
    fn dispatch_window(&self, buffer: Value, shown: Vec<Range<usize>>, point: Option<i64>, wake: &crate::spell::service::Wake) -> Result<()> {
        let Some(text) = self.spell_text(buffer) else { return Ok(()) };
        { let spell = text.spell.borrow(); if !spell.on() || spell.out() { return Ok(()); } }
        let chars = |byte: usize| text.char_of_byte(ByteOffset(byte.min(text.len_bytes()))).map(|c| c.0);
        // Ordinary line boundaries need no margin read on a settled frame.
        let space = |byte: usize| text.byte_at(byte).is_some_and(|b| b.is_ascii_whitespace());
        let boundary = |byte: usize| byte == 0 || byte >= text.len_bytes() || space(byte - 1) || space(byte);
        // Other edges read as far as the whitespace that ends their chunk.
        let before = |byte: usize| (byte.saturating_sub(MARGIN)..byte).rev().find(|&at| space(at)).map(|at| chars(at + 1));
        let after = |byte: usize| (byte..byte + MARGIN).find(|&at| space(at)).map(chars);
        let (len, point) = (text.len_chars(), point.and_then(|p| usize::try_from(p - 1).ok()));
        let (mut spans, mut texts, mut budget) = (Vec::<Range<usize>>::new(), Vec::new(), MOST);
        for shown in shown {
            if budget == 0 { break; }
            let start = chars(shown.start)?;
            let shown_end = chars(shown.end)?;
            let end = shown_end.min(start + budget);
            if start >= end { continue; }
            budget -= end - start;
            let (from, to) = (start.saturating_sub(MARGIN), (end + MARGIN).min(len));
            // No chunk below reaches past FROM..TO: checked through there,
            // the span has nothing to send and its text need not be read.
            if text.spell.borrow().settled(from..to) { continue; }
            let left = if boundary(shown.start) { start } else { before(shown.start).transpose()?.unwrap_or(from) };
            let right = if end < shown_end { to } else if boundary(shown.end) { end } else { after(shown.end).transpose()?.unwrap_or(to) };
            let chunks = self.spell_chunks(buffer, start..end, left..right)?;
            if text.spell.borrow().settled(chunks.clone()) { continue; }
            let read = self.spell_read(buffer, from..to)?;
            for span in text.spell.borrow().plan(chunks, from, &read, (from > 0, to < len), point) {
                // A chunk across a fold's edge is planned from both sides.
                if spans.last().is_some_and(|last| last.end > span.start) { continue; }
                texts.push(read[span.start - from..span.end - from].iter().collect());
                spans.push(span);
            }
        }
        if !spans.is_empty() { text.spell.borrow_mut().send(&spans, texts, Some(wake.clone())); }
        Ok(())
    }

    /// What paint needs of BUFFER's marks over the bytes SPAN, if it is
    /// spell checked and has any there; none where SPAN cannot be read.
    pub(crate) fn spell_paint(&mut self, buffer: Value, span: Range<usize>) -> Option<SpellPaint> {
        let marks = {
            let text = self.spell_text(buffer)?;
            let spell = text.spell.borrow();
            if !spell.on() { return None; }
            spell_marks(text, &spell, span)?.collect::<Vec<_>>()
        };
        if marks.is_empty() { return None; }
        Some(SpellPaint { marks, style: self.spell_style(buffer) })
    }

    /// No policy or face lookup until this text has marks.
    pub(crate) fn spell_style(&mut self, buffer: Value) -> SpellStyle {
        SpellStyle { face: self.intern("flyspell-incorrect"), rules: self.spell_faces(buffer) }
    }

    fn spell_faces(&mut self, buffer: Value) -> SpellFaces {
        let faces = |vm: &mut Vm, name: &str| vm.buffer_variable(buffer, name).and_then(|v| vm.list_values(v)).unwrap_or_default();
        let include = faces(self, "romacs-spell-include-faces");
        let exclude = faces(self, "romacs-spell-exclude-faces");
        SpellFaces { include, exclude }
    }

    /// The face symbols of FACE, a text's `face` value.
    pub(crate) fn face_symbols(&self, face: Value) -> Vec<Value> {
        if self.cons_pair(face).is_ok() { self.list_values(face).unwrap_or_default() } else { vec![face] }
    }
}

#[cfg(test)]
#[expect(clippy::single_range_in_vec_init, reason = "one mark is a case")]
mod tests {
    use super::*;
    #[test]
    fn paint_shows_marks_by_their_text_face() {
        let (code, comment) = (Value::integer(1).expect("small"), Value::integer(2).expect("small"));
        let face = Value::integer(9).expect("small");
        let style = SpellStyle { face, rules: SpellFaces { include: vec![comment], exclude: vec![] } };
        let paint = SpellPaint { marks: vec![4..8, 20..24], style };
        assert_eq!(paint.at(0, &[comment]), (None, 4));
        assert_eq!(paint.at(5, &[comment]), (Some(face), 8));
        assert_eq!(paint.at(5, &[code]), (None, 8));
        assert_eq!(paint.at(30, &[comment]), (None, usize::MAX));
        let style = SpellStyle { face, rules: SpellFaces { include: vec![], exclude: vec![code] } };
        let all = SpellPaint { marks: vec![4..8], style };
        assert_eq!(all.at(4, &[Value::NIL]), (Some(face), 8));
        assert_eq!(all.at(4, &[comment, code]), (None, 8));
    }

    use std::sync::atomic::{AtomicUsize, Ordering};

    /// A session whose `spell` buffer, set up by SETUP, is checked against
    /// a dictionary of `hello`, with the loop's wake counted. An accepted
    /// word is the process's, so a word one test accepts no other expects
    /// marked.
    struct Session { vm: Vm, woken: std::sync::Arc<AtomicUsize>, buffer: Value, dir: std::path::PathBuf }

    impl Session {
        fn new(name: &str, setup: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("romacs-spell-frames-{name}-{}", std::process::id()));
            std::fs::create_dir_all(&dir).expect("dictionary dir");
            std::fs::write(dir.join("t.aff"), "SET UTF-8\n").expect("aff");
            std::fs::write(dir.join("t.dic"), "1\nhello\n").expect("dic");
            let mut vm = Vm::new();
            vm.set_gc_stress(0);
            vm.set_frame_geometry(800, 600, 24, 12).expect("geometry");
            let woken = std::sync::Arc::new(AtomicUsize::new(0));
            let count = woken.clone();
            vm.process_jobs.set_wake(std::sync::Arc::new(move || { count.fetch_add(1, Ordering::SeqCst); }));
            let buffer = vm.eval_source_raw(&format!(r##"(progn (defface flyspell-incorrect '((t :foreground "#ff0000")) "")
                  (set-buffer (get-buffer-create "spell")) (set-window-buffer nil (current-buffer)) {setup}
                  (romacs-spell-set-languages (list (list "t" {:?} {:?} nil))) (current-buffer))"##,
                dir.join("t.aff").display().to_string(), dir.join("t.dic").display().to_string())).expect("setup");
            Self { vm, woken, buffer, dir }
        }

        /// The foreground at byte AT of the text the first window shows.
        fn shown(&mut self, at: usize) -> [u8; 3] {
            let snapshot = self.vm.frame_snapshot(800, 576).expect("frame").windows[0].snapshot.clone();
            let run = snapshot.text.face_runs.iter().find(|run| run.bytes.contains(&at)).expect("a run");
            snapshot.faces[run.face.0 as usize].foreground
        }

        /// Dispatch and land until no window has anything left to check:
        /// whether a window needed repainting.
        fn settle(&mut self) -> bool {
            self.settle_with(|s| s.vm.dispatch_spell())
        }

        fn settle_with(&mut self, dispatch: impl Fn(&mut Self)) -> bool {
            let mut landed = false;
            for _ in 0..4 {
                let before = self.woken.load(Ordering::SeqCst);
                dispatch(self);
                if !self.vm.spell_text(self.buffer).expect("text").spell.borrow().out() { break; }
                let start = std::time::Instant::now();
                while self.woken.load(Ordering::SeqCst) == before {
                    assert!(start.elapsed().as_secs() < 10, "the check never answered");
                    std::thread::sleep(std::time::Duration::from_millis(1));
                }
                landed |= self.vm.land_spell();
            }
            landed
        }
    }

    impl Drop for Session {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    thread_local! {
        /// The characters of a text its checks read (`Vm::spell_read`).
        pub(super) static READ: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    }

    /// Hidden markup cuts a window's text into spans that end at no word's
    /// end, as Org's emphasis and links do, and a link's address is never
    /// shown, so never checked. Once the shown words are checked, a frame
    /// that only moved point reads no more than the words at the cuts.
    #[test]
    fn a_checked_window_of_many_spans_reads_little_of_its_text() {
        let mut s = Session::new("spans", r#"(dotimes (_ 200) (insert "hello hello =hello=, hello [[file:hello][hello]], hello\n"))
              (goto-char 1) (while (re-search-forward "=\\|\\[\\[file:hello\\]\\[\\|\\]\\]" nil t)
                (put-text-property (match-beginning 0) (match-end 0) 'invisible t))
              (goto-char 1)"#);
        let frame = |s: &mut Session| {
            s.shown(0);
            let before = READ.get();
            s.vm.dispatch_spell();
            READ.get() - before
        };
        s.shown(0);
        s.settle();
        let id = s.vm.selected_window_value().and_then(|w| s.vm.window(w).map(|w| w.id)).unwrap();
        let spans = s.vm.display_state.published_spans(id).len();
        assert!(spans > 80, "the markup cuts the text: {spans}");
        let still = frame(&mut s);
        assert!(still < 64 * spans, "{still} characters read for {spans} spans");
        s.vm.eval_source_raw("(forward-line 1)").unwrap();
        assert_eq!(frame(&mut s), still, "point moved");
    }

    #[test]
    fn edits_outside_a_projected_slice_recheck_both_edge_words() {
        let mut s = Session::new("edges", r#"(insert (make-string 300 ?a) " hello qwzx " (make-string 300 ?b))"#);
        let dispatch = |s: &mut Session| {
            let wake = s.vm.process_jobs.wake().unwrap();
            s.vm.dispatch_window(s.buffer, vec![304..308], None, &wake).unwrap();
        };
        let errors = |s: &Session| s.vm.spell_text(s.buffer).unwrap().spell.borrow().errors_in(0..612);
        assert!(s.settle_with(dispatch));
        assert_eq!(errors(&s), [307..311], "only the complete typo is marked");
        s.vm.eval_source_raw(r#"(goto-char 302) (delete-char 1) (insert "j")
                                (goto-char 311) (delete-char 1) (insert "u")"#).unwrap();
        assert!(errors(&s).is_empty(), "editing the end dropped the old mark");
        assert!(s.settle_with(dispatch));
        assert_eq!(errors(&s), [301..306, 307..311]);
        let paint = s.vm.spell_paint(s.buffer, 304..308).unwrap();
        assert!(paint.at(304, &[]).0.is_some());
        assert!(paint.at(306, &[]).0.is_none());
        assert!(paint.at(307, &[]).0.is_some());
        dispatch(&mut s);
        assert!(!s.vm.spell_text(s.buffer).unwrap().spell.borrow().out());
    }

    /// A window's text goes to the thread after a frame, its answer wakes
    /// the loop and lands, and the next frame paints the misspelling, but
    /// for the word being typed, in any window showing it; an accepted
    /// word's mark goes at once.
    #[test]
    fn a_shown_window_is_checked_and_painted() {
        let mut s = Session::new("shown", r#"(insert "hello qwzx vbnq\n") (goto-char 11)
              (set-window-new-pixel (selected-window) 288)
              (set-window-point (split-window-internal (selected-window) 288 nil 0.5) 1)"#);
        let plain = s.shown(7);
        assert!(s.settle(), "the answers changed the marks");
        assert_eq!(s.shown(7), plain, "the word at point, typed in the other window");
        assert_eq!(s.shown(12), [255, 0, 0]);
        assert_eq!(s.shown(1), plain);
        s.vm.eval_source_raw(r#"(romacs-spell-accept "vbnq")"#).expect("accept");
        assert!(s.vm.land_spell(), "an accept drops the marks");
        assert_eq!(s.shown(12), plain);
    }

    #[test]
    fn excluded_errors_land_without_invalidating_the_frame() {
        let mut s = Session::new("excluded", r#"(insert "é defun defun\n") (goto-char 1)
              (set (make-local-variable 'romacs-spell-include-faces) '(font-lock-comment-face font-lock-string-face))
              (set (make-local-variable 'romacs-spell-exclude-faces) '(special-code))
              (put-text-property 3 8 'face 'font-lock-keyword-face)
              (put-text-property 9 14 'face '(special-code font-lock-string-face))"#);
        s.vm.land_spell();
        let plain = s.shown(3);
        let revision = s.vm.spell_text(s.buffer).expect("text").overlay_revision;
        assert!(!s.settle(), "neither error can paint");
        assert_eq!(s.vm.spell_text(s.buffer).expect("text").overlay_revision, revision);
        let errors = s.vm.eval_source(r#"(with-current-buffer "spell" (romacs-spell-errors (point-min) (point-max)))"#)
            .and_then(crate::Local::display).expect("errors");
        assert_eq!(errors, "((3 . 8) (9 . 14))");
        assert_eq!(s.shown(3), plain);
        s.vm.eval_source_raw(r#"(with-current-buffer "spell" (put-text-property 3 8 'face 'font-lock-comment-face))"#)
            .expect("refontify");
        assert_eq!(s.shown(3), [255, 0, 0], "the existing mark now paints");
    }

    #[test]
    fn a_comment_error_after_excluded_code_invalidates_the_frame() {
        let mut s = Session::new("comment", r#"(insert "hello defun defun\n") (goto-char 1)
              (set (make-local-variable 'romacs-spell-include-faces) '(font-lock-comment-face))
              (put-text-property 7 12 'face 'font-lock-keyword-face)
              (put-text-property 13 18 'face 'font-lock-comment-face)"#);
        let plain = s.shown(6);
        assert!(s.settle(), "the second mark paints");
        assert_eq!(s.shown(6), plain);
        assert_eq!(s.shown(12), [255, 0, 0]);
    }

    #[test]
    fn a_word_crossing_into_a_string_invalidates_the_frame() {
        let mut s = Session::new("string", r#"(insert "hello defun\n") (goto-char 1)
              (set (make-local-variable 'romacs-spell-include-faces) '(font-lock-string-face))
              (put-text-property 7 11 'face 'font-lock-keyword-face)
              (put-text-property 11 12 'face 'font-lock-string-face)"#);
        let plain = s.shown(6);
        assert!(s.settle(), "the end of the word paints");
        assert_eq!(s.shown(6), plain);
        assert_eq!(s.shown(10), [255, 0, 0]);
    }

    #[test]
    fn a_mark_excluded_in_the_base_can_paint_in_an_indirect_buffer() {
        let mut s = Session::new("indirect", r#"(insert "hello defun\n") (goto-char 1)
              (set (make-local-variable 'romacs-spell-include-faces) '(font-lock-comment-face))
              (put-text-property 7 12 'face 'font-lock-keyword-face)
              (make-indirect-buffer (current-buffer) "other")"#);
        let plain = s.shown(6);
        assert!(s.settle(), "the other buffer has no face filter");
        assert_eq!(s.shown(6), plain);
        s.vm.eval_source_raw(r#"(set-window-buffer nil (get-buffer "other"))"#).expect("switch view");
        assert_eq!(s.shown(6), [255, 0, 0]);
    }

    /// C-g ends the wait for a region's check; the answer then wakes the
    /// loop and lands like any other. The press comes before the check and
    /// the spell thread is held in another's wake, so the wait's first poll
    /// finds the one and no answer.
    #[test]
    fn a_region_check_left_by_a_quit_wakes_the_loop_and_lands() {
        use crate::spell::service::{self, Job};
        use std::sync::{Arc, Mutex, mpsc};
        let mut s = Session::new("quit", r#"(insert "hello qwzx\n") (goto-char 1)"#);
        s.shown(0);
        let signal = s.vm.quit_signal();
        s.vm.share_quit_signal(signal.clone());
        s.vm.enter_busy();
        let (release, held) = mpsc::channel::<()>();
        let held = Mutex::new(held);
        let wait_for_release = Arc::new(move || { let _ = held.lock().unwrap().recv_timeout(std::time::Duration::from_secs(10)); });
        let _ = service::check(Job { languages: Vec::new(), spans: Vec::new() }, Some(wait_for_release));
        assert!(signal.interrupt());
        let [from, to] = [1, 12].map(|at| Value::integer(at).unwrap());
        let left = crate::prim::Leaf::new(&mut s.vm).spell_check_region(from, to);
        assert!(left.is_err(), "the wait took the C-g");
        assert!(s.vm.spell_text(s.buffer).unwrap().spell.borrow().out());
        // A word another test accepts meanwhile sends the text again.
        let release = std::cell::Cell::new(Some(release));
        assert!(s.settle_with(|s| { drop(release.take()); s.vm.dispatch_spell(); }));
        assert_eq!(s.vm.spell_text(s.buffer).unwrap().spell.borrow().errors_in(0..11), [6..10]);
    }

    /// Text a fold hides is not what a window shows: a long one leaves the
    /// lines after it checked.
    #[test]
    fn a_fold_is_skipped_for_the_text_after_it() {
        let mut s = Session::new("fold", r#"(insert "hello\n") (insert (make-string 70000 ?a))
              (put-text-property 7 (point) 'invisible t) (insert "\nqwzx\n") (goto-char 1)"#);
        // Shown: "hello\n\nqwzx\n".
        let at = 7;
        let plain = s.shown(0);
        assert!(s.settle(), "the answers changed the marks");
        assert_eq!(s.shown(at), [255, 0, 0]);
        assert_eq!(s.shown(0), plain);
    }

    /// A folded word beside shown lines is not checked: a span ending on
    /// a line's newline does not reach the line after it.
    #[test]
    fn a_folded_word_gets_no_mark() {
        let mut s = Session::new("folded", r#"(insert "hello\nqwzx\njkzq\n") (put-text-property 7 11 'invisible t) (goto-char 1)"#);
        s.shown(0);
        assert!(s.settle(), "the answers changed the marks");
        let errors = s.vm.eval_source(r#"(with-current-buffer "spell" (romacs-spell-errors (point-min) (point-max)))"#)
            .and_then(crate::Local::display).expect("errors");
        assert_eq!(errors, "((12 . 16))");
    }

    /// A window with a fold whose next unshown line starts with a
    /// multibyte character is checked all the same.
    #[test]
    fn a_fold_before_multibyte_text_is_checked() {
        let mut s = Session::new("multibyte", r#"(insert "hello\naa") (put-text-property 7 9 'invisible t)
              (insert "\nqwzx\n") (dotimes (_ 80) (insert "\u00e9\u00e9\n")) (goto-char 1)"#);
        // Shown: "hello\n\nqwzx\n" and as many lines after as fit.
        s.shown(0);
        assert!(s.settle(), "the answers changed the marks");
        assert_eq!(s.shown(7), [255, 0, 0]);
    }

    impl Session {
        /// Write the dictionary anew: one that is not UTF-8, or the first.
        fn dictionary(&self, broken: bool) {
            let words: &[u8] = if broken { b"1\nhe\xffllo\n" } else { b"1\nhello\n" };
            std::fs::write(self.dir.join("t.dic"), words).expect("dic");
        }

        /// Choose the dictionary BUFFER has again.
        fn choose_again(&mut self, buffer: &str) {
            let [aff, dic] = ["t.aff", "t.dic"].map(|file| self.dir.join(file).display().to_string());
            self.vm.eval_source_raw(&format!(r#"(romacs-spell-set-languages (list (list "t" {aff:?} {dic:?} nil)) (get-buffer {buffer:?}))"#))
                .expect("choose");
        }

        /// Dispatch and land until no shown text has a check out: whether a
        /// window needed repainting. `settle` waits for the one buffer.
        fn settle_shown(&mut self) -> bool {
            let (start, mut landed) = (std::time::Instant::now(), false);
            loop {
                self.vm.dispatch_spell();
                let out = |window| self.vm.window(window).ok().and_then(|w| self.vm.spell_text(w.buffer)).is_some_and(|t| t.spell.borrow().out());
                if !self.vm.displayed_windows().into_iter().any(out) { return landed; }
                assert!(start.elapsed().as_secs() < 10, "a check never answered");
                std::thread::sleep(std::time::Duration::from_millis(1));
                landed |= self.vm.land_spell();
            }
        }

        /// Add a line to BUFFER, which a frame then shows.
        fn add_line(&mut self, buffer: &str, line: &str) {
            self.vm.eval_source_raw(&format!(r#"(with-current-buffer {buffer:?} (goto-char (point-max)) (insert "{line}\n"))"#)).expect("insert");
            self.shown(0);
        }

        fn errors(&self) -> Vec<Range<usize>> {
            self.vm.spell_text(self.buffer).expect("text").spell.borrow().errors_in(0..100)
        }
    }

    /// Two windows, the second showing OTHER.
    fn beside(other: &str) -> String {
        format!(r"(set-window-new-pixel (selected-window) 288)
            (set-window-buffer (split-window-internal (selected-window) 288 nil 0.5) {other})")
    }

    /// A dictionary that is not UTF-8 is told once for a text two buffers
    /// show. Frames never read it again, repaired or not. Choosing it again
    /// does, and then the text shown all along is marked.
    #[test]
    fn a_broken_dictionary_is_told_once_and_read_again_when_chosen_again() {
        let mut s = Session::new("broken", &format!(r#"(insert "hello qwzx\n") (goto-char 1) {}"#,
            beside(r#"(make-indirect-buffer (current-buffer) "other")"#)));
        s.dictionary(true);
        s.shown(0);
        assert!(!s.settle_shown(), "no mark changed");
        let told = s.vm.take_spell_notices();
        assert!(matches!(told.as_slice(), [problem] if problem.contains("t.dic") && problem.contains("UTF-8")), "{told:?}");
        s.add_line("spell", "jkzq");
        assert!(!s.settle_shown());
        assert!(s.vm.take_spell_notices().is_empty(), "the same problem is not new");

        s.choose_again("other");
        assert!(!s.settle_shown());
        assert_eq!(s.vm.take_spell_notices(), told, "what the user asked again failed again");

        s.dictionary(false);
        s.add_line("spell", "vvkq");
        assert!(!s.settle_shown(), "a frame reads no failed dictionary again");
        assert!(s.errors().is_empty());
        s.choose_again("spell");
        assert!(s.settle_shown());
        assert_eq!(s.errors(), [6..10, 11..15, 16..20]);
        s.choose_again("spell");
        assert_eq!(s.errors().len(), 3, "a dictionary that loaded keeps its marks");
        assert!(s.vm.take_spell_notices().is_empty());
    }

    /// Each text is told of its own failure. One repaired by another's
    /// retry checks again all it checked without the dictionary, as soon as
    /// an answer shows that it loads.
    #[test]
    fn a_text_recovers_when_another_repaired_its_dictionary() {
        let mut s = Session::new("sibling", &format!(r#"(insert "hello qwzx\n") (goto-char 1) {}"#,
            beside(r#"(get-buffer-create "sibling")"#)));
        s.choose_again("sibling");
        s.dictionary(true);
        s.add_line("sibling", "hello jkzq");
        let sibling = s.vm.eval_source_raw(r#"(get-buffer "sibling")"#).expect("sibling");
        assert!(!s.settle_shown());
        assert_eq!(s.vm.take_spell_notices().len(), 2);

        s.dictionary(false);
        s.choose_again("spell");
        assert!(s.settle_shown());
        assert_eq!(s.errors(), [6..10]);
        s.buffer = sibling;
        assert!(s.errors().is_empty(), "the sibling asked nothing yet");
        s.add_line("sibling", "vvkq");
        assert!(s.settle_shown());
        assert_eq!(s.errors(), [6..10, 11..15], "its first line is checked again");
        assert!(s.vm.take_spell_notices().is_empty());
    }

    /// Two languages with one broken personal word list fail alike. When
    /// another text's request repaired only the first, the second's problem
    /// reads the same, and the words settled without the first are checked
    /// again all the same.
    #[test]
    fn a_text_recovers_from_one_of_two_dictionaries_that_failed_alike() {
        let mut s = Session::new("alike", &format!(r#"(insert "hello qwzx\n") (goto-char 1) {}"#,
            beside(r#"(get-buffer-create "sibling")"#)));
        let personal = s.dir.join("personal");
        std::fs::write(&personal, b"Rom\xffacs\n").expect("broken personal");
        let choose = |s: &mut Session, buffer: &str, names: &[&str]| {
            let [aff, dic, personal] = ["t.aff", "t.dic", "personal"].map(|file| s.dir.join(file).display().to_string());
            let languages: Vec<String> = names.iter().map(|name| format!("(list {name:?} {aff:?} {dic:?} {personal:?})")).collect();
            s.vm.eval_source_raw(&format!("(romacs-spell-set-languages (list {}) (get-buffer {buffer:?}))", languages.join(" "))).expect("choose");
        };
        choose(&mut s, "spell", &["t", "u"]);
        choose(&mut s, "sibling", &["t"]);
        s.add_line("sibling", "hello vvkq");
        assert!(!s.settle_shown());
        let told = s.vm.take_spell_notices();

        std::fs::write(&personal, "Romacs\n").expect("repaired personal");
        choose(&mut s, "sibling", &["t"]);
        assert!(s.settle_shown(), "the sibling recovers");
        assert!(s.errors().is_empty(), "this text asked nothing yet");
        s.add_line("spell", "jkzq");
        assert!(s.settle_shown());
        assert_eq!(s.errors(), [6..10, 11..15], "the first line is checked again");
        assert!(s.vm.take_spell_notices().is_empty(), "no problem is new");
        assert_eq!(told.len(), 2, "each text is told");
        assert!(told.iter().all(|problems| problems.matches("UTF-8").count() == 1), "a shared problem once: {told:?}");
    }

    /// Of two broken dictionaries one is repaired. A request that reads it
    /// again still fails for the other, and the words shown all along are
    /// checked with the one that now loads.
    #[test]
    fn a_request_that_still_fails_has_the_repaired_dictionary_mark_the_text() {
        for (name, form) in [("suggest", r#"(romacs-spell-suggest "helo")"#), ("misspelled", r#"(romacs-spell-misspelled "helo")"#)] {
            let mut s = Session::new(&format!("partial-{name}"), r#"(insert "hello qwzx\n") (goto-char 1)"#);
            let [aff, dic, other] = ["t.aff", "t.dic", "u.dic"].map(|file| s.dir.join(file).display().to_string());
            s.dictionary(true);
            std::fs::copy(&dic, &other).expect("broken too");
            s.vm.eval_source_raw(&format!(r#"(romacs-spell-set-languages (list (list "t" {aff:?} {dic:?} nil) (list "u" {aff:?} {other:?} nil)))"#))
                .expect("choose");
            s.shown(0);
            assert!(!s.settle_shown());
            assert_eq!(s.vm.take_spell_notices().len(), 1, "{name}");

            s.dictionary(false);
            let error = s.vm.eval_source(form).and_then(crate::Local::display).expect_err("one is still broken");
            assert!(error.contains("u.dic") && !error.contains("t.dic"), "{name}: {error}");
            s.shown(0);
            assert!(s.settle_shown(), "{name}: the settled words are checked again");
            assert_eq!(s.errors(), [6..10], "{name}");
            assert!(s.vm.take_spell_notices().is_empty(), "{name}: the error told what is left");
        }
    }

    /// One answer can hold both: marks from the dictionary that loaded, and
    /// why the other did not.
    #[test]
    fn a_problem_and_a_changed_mark_are_reported_apart() {
        let mut s = Session::new("both", r#"(insert "hello qwzx\n") (goto-char 1)"#);
        let [aff, dic] = ["t.aff", "t.dic"].map(|file| s.dir.join(file).display().to_string());
        let missing = s.dir.join("u.dic").display().to_string();
        s.vm.eval_source_raw(&format!(r#"(romacs-spell-set-languages (list (list "t" {aff:?} {dic:?} nil) (list "u" {aff:?} {missing:?} nil)))"#))
            .expect("choose");
        s.shown(0);
        assert!(s.settle_shown(), "the mark counts");
        assert_eq!(s.errors(), [6..10]);
        assert_eq!(s.vm.take_spell_notices().len(), 1);
    }
}
