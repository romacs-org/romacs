//! Long lines with prefixes, edited: their rows resume as other lines' do.
use super::{Rng, both, frame, simple_word, snapshot};
use romacs_layout_input::{FaceHandle, Hscroll, LineWrap, Prefix, PrefixRun, TextSlice, WindowSnapshot};
use std::{ops::Range, sync::Arc};

/// A window of one long line, wrapped by WRAP.
fn window(rng: &mut Rng, wrap: LineWrap) -> WindowSnapshot {
    let mut window = snapshot(rng, 1);
    let long = (0..400).map(|_| simple_word(rng)).collect::<Vec<_>>().join(" ");
    (window.wrap, window.hscroll, window.height, window.width, window.vscroll_px, window.start_byte) = (wrap, Hscroll::default(), 900, 500, 0, 0);
    (window.stretches, window.images, window.wrap_flips, window.line_numbers) = (vec![], vec![], vec![], None);
    window.text = TextSlice { utf8: long + "\n", face_runs: vec![], raw: vec![], extends: vec![] };
    window
}

/// BYTES with TEXT in face FACE before their rows after the first.
fn hung(bytes: Range<usize>, text: &str, face: u32) -> PrefixRun {
    PrefixRun { bytes, line: None, wrap: Some(Arc::new(Prefix::Text(text.chars().map(|ch| (ch, FaceHandle(face))).collect()))) }
}

/// A list item that streams in wraps its last rows only.
#[test]
fn an_append_to_a_hung_line_wraps_its_last_rows() {
    let mut engine = crate::test_fonts::engine();
    let mut window = window(&mut Rng(17), LineWrap::Word);
    let mut wrapped = vec![];
    for step in 0..8 {
        let end = window.text.utf8.len() - 1;
        window.text.utf8.insert_str(end, " and twenty more ch");
        window.point_byte = window.text.utf8.len() - 1;
        window.prefixes = vec![hung(0..window.text.utf8.len(), "   ", 0)];
        let before = engine.counts().0.rows_wrapped;
        both(&mut engine, &frame(vec![window.clone()]), step + 1);
        wrapped.push(engine.counts().0.rows_wrapped - before);
    }
    assert!(wrapped[0] > 20 && wrapped[1..].iter().all(|&rows| rows <= 4), "{wrapped:?}");
}

/// Words come and go before, in and after two hung parts of a line, whose
/// bounds, prefixes and faces change too.
#[test]
fn edits_to_a_hung_line_lay_out_as_whole() {
    for (seed, wrap) in [(3u64, LineWrap::Word), (5, LineWrap::Window), (7, LineWrap::Word), (13, LineWrap::Window)] {
        let mut rng = Rng(seed);
        let mut engine = crate::test_fonts::engine();
        let mut window = window(&mut rng, wrap);
        let (mut bound, mut marks) = (window.text.utf8.len() / 2, [("  ", 0), ("> ", 1)]);
        for step in 0..80 {
            let len = window.text.utf8.len();
            let at = if step % 3 == 0 { len - 1 } else { (0..=rng.below(len - 1)).rev().find(|&at| window.text.utf8.is_char_boundary(at)).unwrap() };
            if step % 5 == 4 {
                // Up to three characters, the newline aside.
                let end = window.text.utf8[at..len - 1].char_indices().map(|(i, c)| at + i + c.len_utf8()).take(1 + rng.below(3)).last().unwrap_or(at);
                window.text.utf8.replace_range(at..end, "");
                if at < bound { bound = at.max(bound.saturating_sub(end - at)); }
            } else {
                let word = simple_word(&mut rng) + " ";
                window.text.utf8.insert_str(at, &word);
                if at < bound { bound += word.len(); }
            }
            let len = window.text.utf8.len();
            match step % 8 {
                2 => bound = (0..=rng.below(len)).rev().find(|&at| window.text.utf8.is_char_boundary(at)).unwrap(),
                5 => marks[rng.below(2)] = *rng.pick(&[("", 0), ("  ", 0), ("  ", 1), ("> ", 1), ("> ", 2), ("سلام ", 1)]),
                _ => {}
            }
            window.point_byte = at;
            window.prefixes = vec![hung(0..bound, marks[0].0, marks[0].1), hung(bound..window.text.utf8.len(), marks[1].0, marks[1].1)];
            window.prefixes.retain(|run| !run.bytes.is_empty());
            both(&mut engine, &frame(vec![window.clone()]), step + 1);
        }
        let counts = engine.counts().0;
        assert!(counts.lines_resumed > 20 && counts.resyncs > 0, "{wrap:?}: {counts:?}");
    }
}
