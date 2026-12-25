use super::*;
use crate::layout_view::BufferView;
use romacs_layout_input::TextView;

thread_local! {
    /// Search for the paragraph each time, as if no text answered at once.
    pub(super) static SEARCH: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

fn setup(source: &str) -> (Vm, Value, Value) {
    let mut vm = Vm::new();
    vm.set_frame_geometry(800, 600, 20, 10).unwrap();
    vm.eval_source_raw(source).unwrap();
    let window = vm.selected_window_value().unwrap();
    let buffer = vm.window(window).unwrap().buffer;
    (vm, window, buffer)
}

#[test]
fn neutral_lines_in_different_paragraphs_and_offscreen_edits() {
    let (mut vm, window, buffer) = setup(r#"(progn (insert "שלום\n123\n\nabc\n123") (goto-char 6))"#);
    let all = vm.display_snapshot(800, 600).unwrap();
    let first = "שלום\n".len();
    let last = "שלום\n123\n\nabc\n".len();
    assert_eq!(all.bidi.at(first), Some(true));
    assert_eq!(all.bidi.at(last), Some(false));
    let shown = vm.window_text_kept(window, 0, Some(first..first + 3), false, None).unwrap();
    assert_eq!(shown.text.utf8, "123");
    assert_eq!(vm.shown_bidi(window, buffer, &shown).unwrap().at(0), Some(true));
    assert_eq!(vm.shown_text(buffer).unwrap().point.0, first);
    vm.eval_source_raw("(narrow-to-region 6 9)").unwrap();
    assert_eq!(vm.shown_bidi(window, buffer, &shown).unwrap().at(0), Some(false));
    vm.eval_source_raw(r#"(progn (widen) (goto-char 1) (delete-region 1 5) (insert "abcdefgh"))"#).unwrap();
    assert_eq!(vm.shown_bidi(window, buffer, &shown).unwrap().at(0), Some(false));
}

#[test]
fn direct_views_and_publication_agree_across_narrowing_and_unibyte() {
    let (mut vm, window, buffer) = setup(r#"(progn (insert "abc\n\u2067abc\u2069 שלום\n123")
        (narrow-to-region 5 (point-max)) (goto-char 5))"#);
    let shown = vm.display_snapshot(800, 600).unwrap();
    vm.with_layout_bidi(window, buffer, |vm, policy, base| {
        let text = vm.shown_text(buffer)?;
        let view = BufferView::new(text).with_paragraph(base);
        for at in [0, shown.text.utf8.len() - 3] {
            assert_eq!(shown.bidi.at(at), Some(true));
            assert_eq!(policy.base(&view, at + 4), shown.bidi.at(at));
        }
        Ok(())
    }).unwrap();
    vm.eval_source_raw("(progn (widen) (set-buffer-multibyte nil))").unwrap();
    assert!(!vm.display_snapshot(800, 600).unwrap().bidi.enabled());
}

#[test]
fn a_warm_snapshot_depends_on_direction_regexp_reordering_and_brackets() {
    let (mut vm, _, _) = setup(r#"(progn (insert "abc\n--\nمرحبا") (goto-char 1))"#);
    let initial = vm.display_snapshot(800, 600).unwrap();
    let at = "abc\n--\n".len();
    assert_eq!(initial.bidi.at(at), Some(false));
    vm.eval_source_raw(r#"(setq bidi-paragraph-start-re "^--$")"#).unwrap();
    let split = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(split.bidi.at(at), Some(true));
    assert!(!initial.lays_out_like(&split));
    vm.eval_source_raw("(setq bidi-inhibit-bpa t)").unwrap();
    let inhibited = vm.display_snapshot(800, 600).unwrap();
    assert!(inhibited.bidi.inhibit_bpa());
    assert!(!inhibited.paints_like(&split));
    vm.eval_source_raw("(setq bidi-paragraph-direction 'left-to-right)").unwrap();
    let forced = vm.display_snapshot(800, 600).unwrap();
    assert!(forced.bidi.enabled());
    assert_eq!(forced.bidi.at(at), Some(false));
    vm.eval_source_raw("(setq bidi-paragraph-direction 'right-to-left)").unwrap();
    assert_eq!(vm.display_snapshot(800, 600).unwrap().bidi.at(0), Some(true));
    vm.eval_source_raw("(setq redisplay--inhibit-bidi t)").unwrap();
    assert!(!vm.display_snapshot(800, 600).unwrap().bidi.enabled());
    vm.eval_source_raw("(setq redisplay--inhibit-bidi nil bidi-display-reordering nil)").unwrap();
    assert!(!vm.display_snapshot(800, 600).unwrap().bidi.enabled());
}

#[test]
fn replacement_is_neutral_for_commands_and_layout() {
    let (mut vm, _, _) = setup(r#"(progn (insert "abc שלום")
        (put-text-property 1 4 'display "xyz") (goto-char 1))"#);
    assert_eq!(vm.eval_source("(current-bidi-paragraph-direction)").unwrap().display().unwrap(), "right-to-left");
    assert_eq!(vm.display_snapshot(800, 600).unwrap().bidi.at(0), Some(true));
}

#[test]
fn replacement_offsets_are_logical_even_with_unmatched_controls() {
    let (mut vm, window, buffer) = setup(r#"(progn (insert "x#abc")
        (put-text-property 2 3 'display "\u2069\u202eא") (goto-char 3))"#);
    let shown = vm.shown_query_span(window, buffer, 2..5, None).unwrap();
    let text = "x\u{2069}\u{202e}אabc";
    let suffix = text.len() - 3;
    assert_eq!(shown.text.utf8, text);
    assert_eq!(shown.display_byte(2), suffix);
    assert_eq!(shown.buffer_byte(suffix - 2), 1);
    assert_eq!(shown.buffer_byte(suffix), 2);
    let policy = vm.shown_bidi(window, buffer, &shown).unwrap();
    assert_eq!(policy.objects(), std::slice::from_ref(&(1..suffix)));
    let snapshot = vm.display_snapshot(800, 600).unwrap();
    assert_eq!(snapshot.text.utf8, text);
    assert_eq!(snapshot.bidi, policy);
}

#[test]
fn an_ascii_source_can_display_a_non_ascii_prefix() {
    let (mut vm, window, buffer) = setup(r#"(progn (insert "x 123")
        (put-text-property 1 2 'display "שלום") (goto-char 3))"#);
    let shown = vm.shown_query_span(window, buffer, 2..5, None).unwrap();
    assert_eq!(shown.text.utf8, "שלום 123");
    assert_eq!(shown.display_byte(2), "שלום ".len());
}

#[test]
fn a_partial_span_keeps_isolates_and_the_following_text() {
    let (mut vm, window, buffer) = setup(r#"(progn (insert "a\u2067שלום 123\u2069z\nplain") (goto-char 1))"#);
    let start = "a\u{2067}שלום ".len();
    let shown = vm.shown_query_span(window, buffer, start..start + 2, None).unwrap();
    assert_eq!(shown.text.utf8, "a\u{2067}שלום 123\u{2069}z\n");
    assert_eq!(shown.display_byte(start), start);
    let view = BufferView::new(vm.shown_text(buffer).unwrap());
    assert!(!view.simple_ltr(start));
    assert!(view.simple_ltr(shown.range.end));
}

/// What can turn a paragraph, or keep it from turning, and plain text.
const PIECES: [&str; 29] = ["α", "λόγος", "▾", "\u{e0b0}", "1", " ", "\t", "abc", "—", "\n", "\n\n", "\n \t\n", "\n\u{c}\n", "\u{c}", "\n\u{c} \n", "\u{2029}", "\u{2066}",
    "\u{2068}", "\u{2069}", "ש", "ש", "مر", "١", "\u{200f}", "\u{61c}", "\u{202b}", "\u{202e}", "\u{2067}", "\u{2069}"];

/// Random edits of a text made of a few pieces, so that they meet often.
struct Edits { dice: u64, pieces: [&'static str; 5] }

impl Edits {
    fn new(seed: u64) -> Self {
        let mut edits = Self { dice: 0x9e37_79b9_7f4a_7c15_u64.wrapping_mul(seed), pieces: ["\n"; 5] };
        match seed % 5 {
            // A letter inside an isolate settles nothing for what follows it,
            // which a next line without a letter of its own shows.
            0 => edits.pieces = ["\n1", "α", "ש", "\u{2066}α\u{2069}", "\u{2066}"],
            // An object over a newline leaves an isolate open past it.
            1 => edits.pieces = ["\n", "α", "α\u{2069}ש", "\u{2066}", "\u{2066}\n"],
            // Blanks that end a paragraph, and yet start none.
            4 => edits.pieces = [["\n\u{c} \n", "\n\u{c}\n"][edits.below(2)], "α\n", "ש", [" ", "\u{c}", "1"][edits.below(3)], "\n"],
            _ => for at in 1..5 { edits.pieces[at] = edits.pick(&PIECES); },
        }
        edits
    }

    fn below(&mut self, n: usize) -> usize {
        self.dice ^= self.dice << 13;
        self.dice ^= self.dice >> 7;
        self.dice ^= self.dice << 17;
        usize::try_from(self.dice >> 33).unwrap() % n
    }

    fn pick<'a>(&mut self, from: &[&'a str]) -> &'a str { from[self.below(from.len())] }

    fn text(&mut self) -> String {
        let pieces = self.pieces;
        (0..=self.below(8)).map(|_| self.pick(&pieces)).collect()
    }

    fn next(&mut self) -> String {
        let (a, b) = (self.below(1000), self.below(4));
        let at = format!("(let* ((a (+ (point-min) (% {a} (1+ (- (point-max) (point-min)))))) (b (min (point-max) (+ a {b}))))");
        match self.below(13) {
            0 => format!("{at} (delete-region a b))"),
            1..4 => format!("{at} (put-text-property a b 'display {}))", self.pick(&["\"xyz\"", "\"ש\"", "'(space :width 1)", "nil"])),
            4 => format!("{at} (overlay-put (make-overlay a b) 'before-string \"ש\"))"),
            5 => format!("{at} (narrow-to-region a (point-max)))"),
            6 => "(widen)".into(),
            7 => format!("(setq bidi-paragraph-{} {})", self.pick(&["start-re", "separate-re"]), self.pick(&["nil", "\"^1\"", "\"ש\"", "\"α\""])),
            12 => format!("(save-excursion (goto-char (point-min)) (if (re-search-forward \"\\n\" nil t {})
                (put-text-property (1- (point)) (point) 'display \" \")))", b + 1),
            8 if a < 200 => format!("{at} (goto-char a) (insert \"\\377\"))"),
            _ => format!("{at} (goto-char a) (insert {:?}))", self.text()).replace("\\u{", "\\N{U+"),
        }
    }
}

/// What layout takes for each line, and a command at each character.
fn directions(vm: &mut Vm, window: Value, buffer: Value) -> (Vec<bool>, String) {
    let lines = vm.with_layout_bidi(window, buffer, |vm, policy, base| {
        let text = vm.shown_text(buffer)?;
        let (low, high) = (text.accessible().start.0, text.accessible().end.0);
        let mut starts = vec![low];
        while let Some(nl) = text.newline_after(ByteOffset(*starts.last().unwrap()).0, high) { starts.push(nl + 1); }
        // Both ways over the lines, as one pass may go.
        Ok(starts.iter().chain(starts.iter().rev()).map(|&at| policy.at(at).unwrap_or_else(|| base.unwrap()(at))).collect())
    }).unwrap();
    let points = vm.eval_source("(let (all) (save-excursion (goto-char (point-min))
        (while (progn (push (eq (current-bidi-paragraph-direction) 'right-to-left) all) (not (eobp))) (forward-char))) all)");
    (lines, points.unwrap().display().unwrap())
}

#[test]
fn a_pattern_or_an_object_inside_a_line_is_searched_for() {
    let rtl = |vm: &mut Vm, point: usize| {
        let answer = vm.eval_source(&format!("(progn (goto-char {point}) (current-bidi-paragraph-direction))"));
        answer.unwrap().display().unwrap() == "right-to-left"
    };
    let (mut vm, ..) = setup(r#"(progn (insert "aא") (setq bidi-paragraph-start-re "א"))"#);
    assert!(rtl(&mut vm, 2));
    let (mut vm, ..) = setup(r#"(progn (insert "\u2066\nA\u2069א") (put-text-property 2 3 'display " "))"#);
    assert!(rtl(&mut vm, 3));
}

#[test]
fn a_command_scans_no_ascii_text() {
    const LEN: usize = 300_000;
    let (mut vm, _, buffer) = setup(&format!("(dotimes (_ {}) (insert \"a\\n\"))", LEN / 2));
    assert_eq!(vm.eval_source("(current-bidi-paragraph-direction)").unwrap().display().unwrap(), "left-to-right");
    let unread = std::cell::Cell::new(0);
    let count = |n| {
        unread.set(unread.get() + n);
        true
    };
    let shown = vm.shown_text(buffer).unwrap();
    assert!(shown.store_text().free_of_rtl(0..LEN, count));
    assert_eq!(unread.replace(0), LEN);
    assert_eq!(shown.store_text().last_blank(0..LEN, count), Some(0));
    assert_eq!(unread.get(), LEN);
}

/// The direction at byte AT of the current buffer, and the matches tried for it.
fn matches_for(vm: &mut Vm, at: usize) -> (Direction, usize) {
    let patterns = [bidi::START_RE, bidi::SEPARATE_RE, bidi::TRAILING_BLANK_RE].map(pattern);
    let mut tried = 0;
    let direction = vm.with_buffer_looking_at(false, &patterns, |_, _| None, |_, text, _, looks| {
        Paragraphs::asking(&patterns[1].bytes).at(text, at, &mut |re, pos| {
            tried += 1;
            looks(re as usize, pos)
        })
    });
    (direction.ok().unwrap().unwrap(), tried)
}

/// Digits enough to ask the text for the next letter, which is far past the
/// end of their paragraph and of any search.
#[test]
fn a_search_for_a_letter_reads_no_more_text_than_it_may() {
    const FAR: usize = 2 << 20;
    let (mut vm, _, buffer) = setup(&format!(r#"(insert (make-string 1024 ?1) "\n1\n\n" (make-string {FAR} ?1) "א")"#));
    assert_eq!(matches_for(&mut vm, 0).0, Direction::LeftToRight);
    let unread = std::cell::Cell::new(0);
    let text = vm.shown_text(buffer).unwrap().store_text();
    let count = |n| {
        unread.set(unread.get() + n);
        true
    };
    assert!(text.letterless(1028..1028 + FAR, count).is_some());
    assert!(unread.get() > FAR - 200_000, "{} of {FAR} bytes were not read", unread.get());
}

#[test]
fn paragraphs_of_form_feeds_and_digits_are_passed_over_at_once() {
    let (mut vm, _, buffer) = setup(r#"(insert "א\n" (apply #'concat (make-list 50000 "\f\n1\n")) "1")"#);
    let end = vm.shown_text(buffer).unwrap().accessible().end.0;
    let (direction, tried) = matches_for(&mut vm, end);
    assert_eq!(direction, Direction::RightToLeft);
    assert!(tried < 20, "{tried} matches");
}

#[test]
fn the_shortcut_gives_every_line_the_direction_a_search_gives() {
    let (mut answered, mut turned) = (0, 0);
    for seed in 1..=150 {
        let (mut vm, window, buffer) = setup("(insert \"α\")");
        // A paragraph that starts inside a line.
        if seed % 5 == 2 { vm.eval_source_raw("(setq bidi-paragraph-start-re \"ש\")").unwrap(); }
        let mut edits = Edits::new(seed);
        for step in 0..14 {
            let edit = edits.next();
            vm.eval_source_raw(&edit).unwrap_or_else(|e| panic!("{edit}: {e}"));
            let quick = directions(&mut vm, window, buffer);
            SEARCH.set(true);
            let searched = directions(&mut vm, window, buffer);
            SEARCH.set(false);
            assert_eq!(quick, searched, "seed {seed} step {step} after {edit} in {}",
                vm.eval_source("(buffer-string)").unwrap().display().unwrap());
            turned += usize::from(quick.0.contains(&true));
            answered += usize::from(vm.bidi_options(buffer).unwrap().at(0).is_some());
        }
    }
    assert!(turned > 100 && answered > 100, "{turned} texts turned, {answered} were answered at once");
}
