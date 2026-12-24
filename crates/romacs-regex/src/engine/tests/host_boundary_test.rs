//! The host boundary itself: what the engine reads through its quit probe,
//! `Tables`, and `CaseTable`.

use crate::CaseTable;
use crate::SyntaxClass;
use crate::engine::pattern::{CompiledPattern, regex_compile};
use crate::engine::facts::{Facts, Run, Tables};
use crate::standard::Standard;
use crate::engine::translate::CaseTranslation;
use crate::engine::run::Stop;
use crate::engine::search::{STARTS, Search, Window};
use crate::test_utils::{find, find_within, lab, re_search};
use std::cell::Cell;

/// C-g stops a long search wherever it is, forward and backward.
#[test]
fn a_quit_stops_a_long_search_soon() {
    thread_local! {
        static LEFT: Cell<u32> = const { Cell::new(0) };
        static AFTER: Cell<u32> = const { Cell::new(0) };
    }
    let compiled = regex_compile(r"\(\(a*\)*\)*b", false, false).unwrap();
    let text = "a".repeat(200_000);
    let size = text.len().cast_signed();
    let quit = || {
        if LEFT.get() == 0 { AFTER.set(AFTER.get() + 1); return true; }
        LEFT.set(LEFT.get() - 1);
        false
    };
    let mut seen = Vec::new();
    for (start, range) in [(0, size), (text.len(), -size)] {
        for left in [0, 1, 5] {
            LEFT.set(left);
            AFTER.set(0);
            let search = || find(&compiled, text.as_bytes(), start, range, &Standard, 0, false);
            seen.push((lab(|lab| lab.quit = quit, search).0, AFTER.get()));
        }
    }
    assert!(seen.iter().all(|seen| *seen == (Err(Stop::Quit), 1)), "{seen:?}");
}

/// A probe that asks for a quit once it has been asked LEFT times.
fn quits_after(left: usize) -> fn() -> bool {
    thread_local! {
        static LEFT: Cell<usize> = const { Cell::new(0) };
    }
    LEFT.set(left);
    || LEFT.replace(LEFT.get().saturating_sub(1)) == 0
}

/// Work that never fails, or fails without a try, looks for a quit too:
/// about every 4096 characters.
#[test]
fn long_scans_stop_at_a_quit() {
    let run = "a".repeat(1 << 20);
    let (twice, other) = (format!("{}!{}", &run[..1 << 19], "A".repeat(1 << 19)), format!("{run}{run}b"));
    for (source, fold, text) in [
        ("a*", false, &run), ("a*?$", false, &run), ("a*[^a]", false, &run), ("a+b", false, &run),
        (r"\(?:a*\)*;", false, &run), (r"\(a*\)!\1", true, &twice), (r"a\{60000\}c", false, &other),
    ] {
        let pattern = regex_compile(source, false, fold).unwrap();
        let search = || find(&pattern, text.as_bytes(), 0, text.len().cast_signed(), &Standard, 0, false);
        let quit = quits_after(100);
        assert_eq!(lab(|lab| lab.quit = quit, search).0, Err(Stop::Quit), "{source}");
    }
}

/// A short search ends without a look, and a run of them looks as often as
/// one long search does.
#[test]
fn short_searches_together_look_for_a_quit() {
    let pattern = regex_compile("b", false, false).unwrap();
    let looks = Cell::new(0);
    let quit = || { looks.set(looks.get() + 1); false };
    let window = Window { text: b"aab", stop: 3, more: false, base: 0, facts: None, mark: 0, quit: &quit };
    let mut search = Search::default();
    let mut repeat = |times| for _ in 0..times {
        search.renew();
        assert!(search.find(&pattern, window, 0, 3).is_ok_and(|found| found.is_some()));
    };
    repeat(10);
    assert_eq!(looks.get(), 0);
    repeat(100_000);
    assert!((25..=250).contains(&looks.get()), "{}", looks.get());
}

/// How much text lies ahead costs a match nearby no look. A scan that long
/// looks, and so do windows that make it up together.
#[test]
fn only_what_a_search_passes_over_owes_a_look() {
    let pattern = regex_compile("b", false, false).unwrap();
    let looks = Cell::new(0);
    let quit = || { looks.set(looks.get() + 1); false };
    let run = "a".repeat(4 * STARTS);
    let (text, near) = (run.as_bytes(), format!("ab{run}"));
    let window = |text| Window { text, stop: usize::MAX, more: false, base: 0, facts: None, mark: 0, quit: &quit };
    for size in [STARTS - 1, STARTS, STARTS + 1, 4 * STARTS] {
        assert!(Search::default().find(&pattern, window(&near.as_bytes()[..size]), 0, size).is_ok_and(|found| found.is_some()));
        assert_eq!(looks.take(), 0, "{size} bytes ahead");
    }
    assert_eq!(Search::default().find(&pattern, window(text), 0, text.len()), Ok(None));
    assert!(looks.take() >= 3, "one long scan");
    let mut search = Search::default();
    for part in text.chunks(STARTS / 4) { assert_eq!(search.find(&pattern, window(part), 0, part.len()), Ok(None)); }
    assert!(looks.take() >= 3, "sixteen windows of a quarter each");
    let stop = quits_after(2);
    let search = || find(&pattern, text, 0, text.len().cast_signed(), &Standard, 0, false);
    assert_eq!(lab(|lab| lab.quit = stop, search).0, Err(Stop::Quit));
}

/// What a search answers and spends does not depend on the searches before
/// it: neither when it follows every path at once nor when it gives up.
#[test]
fn a_search_does_the_same_after_any_other() {
    let before = regex_compile("a*", false, false).unwrap();
    let expensive = [(r"\(?:a*\)*b", 5000), (r"\(\(a*\)*\)*b", 300), (r"\(?:\(?:a\|aa\)\{1,64\}\)\{1,63\}b", 1000)];
    let mut gave_up = 0;
    for (source, size) in expensive {
        let pattern = regex_compile(source, false, false).unwrap();
        let text = "a".repeat(size);
        let run = |search: &mut Search, pattern: &CompiledPattern, text: &str| {
            let window = Window { text: text.as_bytes(), stop: text.len(), more: false, base: 0, facts: None, mark: 0, quit: &|| false };
            (search.find(pattern, window, 0, text.len()), search.work())
        };
        let answers: Vec<_> = [None, Some(0), Some(1), Some(500), Some(1024), Some(3000), Some(4090), Some(4097), Some(9000)].into_iter().flat_map(|size| {
            [false, true].map(|fresh| {
                let mut search = Search::default();
                if let Some(size) = size { assert!(run(&mut search, &before, &"a".repeat(size)).0.is_ok()); }
                // Another search of the same host, or a host's first.
                if fresh { drop(search); search = Search::default(); } else { search.renew(); }
                run(&mut search, &pattern, &text)
            })
        }).collect();
        assert!(answers[0].1 > 4096, "{source}: it spends more than a stretch");
        assert!(answers.iter().all(|answer| *answer == answers[0]), "{source}: {answers:?}");
        gave_up += usize::from(matches!(answers[0].0, Err(Stop::GaveUp(_))));
    }
    assert_eq!(gave_up, 1, "one of them reaches its limit");
}

/// So does a loop that only succeeds, whatever instruction ends its body.
#[test]
fn a_loop_that_only_succeeds_stops_at_a_quit() {
    let text = format!("{}z", "é".repeat(1 << 19));
    for source in [r"\(?:[^zλ]é\)+z", r"\(?:[^zλ]é\)+?z", r"\(?:[^zλ]é\)*z", r"\(?:[^zλ]é\)\{2,\}z", r"\(?:\(?:é\|x\)é?\)+z", r"\([^z]é\|\)+z"] {
        for posix in [false, true] {
            let pattern = regex_compile(source, posix, false).unwrap();
            let search = || find(&pattern, text.as_bytes(), 0, text.len().cast_signed(), &Standard, 0, false);
            let quit = quits_after(50);
            assert_eq!(lab(|lab| lab.quit = quit, search).0, Err(Stop::Quit), "{source} posix={posix}");
        }
    }
}

/// The compiler looks as it reads, and as it folds a wide range.
#[test]
fn a_long_compilation_stops_at_a_quit() {
    for (source, left) in [(r"\(?:ab\)\{2\}".repeat(3000), 100), ("[é-\u{10ffff}]".to_owned(), 20), (format!("[{}]", "É".repeat(80_000)), 1000)] {
        let text = crate::EmacsStr::multibyte(source.as_bytes());
        let compiled = crate::regex_compile_lisp_with_translation(&text, false, Some(CaseTranslation::standard()), &quits_after(left));
        assert!(compiled.is_err_and(|error| error.is_quit()), "{} bytes", source.len());
    }
}

/// A host table that changes: `x` is a word constituent or not.
struct MutableTable {
    x_is_word: Cell<bool>,
}

impl Tables for MutableTable {
    fn class(&self, _: u64, code: u32) -> SyntaxClass {
        if code != u32::from('x') { return Standard.class(0, code); }
        if self.x_is_word.get() { SyntaxClass::Word } else { SyntaxClass::Punctuation }
    }

    fn member(&self, set: u8, code: u32) -> bool {
        Standard.member(set, code)
    }
}

/// A compiled pattern keeps no answer of the host's tables.
#[test]
fn a_pattern_reading_the_lookup_follows_the_host_table() {
    let table = MutableTable { x_is_word: Cell::new(false) };
    let compiled = regex_compile("\\sw+;", false, false).unwrap();
    let run = || re_search(&compiled, b"x;", 0, 2, &table, 0).map(|(at, _)| at);
    assert_eq!(run(), None, "x is punctuation: no word run");
    table.x_is_word.set(true);
    assert_eq!(run(), Some(0), "the host's edit is seen at once");
}

/// A host's case table folds what it says, inside and outside ASCII.
#[test]
fn a_host_case_table_is_what_folds() {
    #[derive(Debug)]
    struct Swapped;
    impl CaseTable for Swapped {
        fn translate(&self, c: u32) -> u32 {
            match c { 0x416 => 0x436, 0x7e => 0x20, 0xe9 => 0x65, c => c }
        }
    }
    let table = CaseTranslation::from_case_table(std::sync::Arc::new(Swapped));
    let source = crate::EmacsStr::multibyte("\u{436} e".as_bytes());
    let compiled = crate::regex_compile_lisp_with_translation(&source, false, Some(table), &|| false).unwrap();
    for (text, at) in [("x\u{416}~\u{e9}", Some(1)), ("\u{436} e", Some(0)), ("\u{436} E", None)] {
        let found = re_search(&compiled, text.as_bytes(), 0, text.len().cast_signed(), &Standard, 0);
        assert_eq!(found.map(|(at, _)| at), at, "{text:?}");
    }
}

/// Where the table folds an ASCII letter out of ASCII, as Turkish does `I`,
/// a literal of a unibyte pattern keeps the letter, which unibyte text alone
/// then holds; a multibyte one and a set hold what it folds to. As in GNU.
#[test]
fn an_ascii_letter_folding_out_of_ascii() {
    #[derive(Debug)]
    struct Turkish;
    impl CaseTable for Turkish {
        fn translate(&self, c: u32) -> u32 {
            match c { 0x49 => 0x131, 0x130 => 0x69, 0x41..=0x5a => c + 32, c => c }
        }
    }
    let texts = [("I", false), ("I", true), ("\u{131}", true), ("i", false), ("\u{130}", true), ("1", false), ("1", true)];
    let hits = |source: &str, multibyte: bool| {
        let source = crate::EmacsStr::new(source.as_bytes(), multibyte);
        let table = CaseTranslation::from_case_table(std::sync::Arc::new(Turkish));
        let mut compiled = crate::regex_compile_lisp_with_translation(&source, false, Some(table), &|| false).unwrap();
        texts.map(|(text, multibyte)| {
            compiled.set_target_multibyte(multibyte);
            // Behind a character, for what a search and a match begin with.
            let after = format!("-{text}{text}x");
            re_search(&compiled, after.as_bytes(), 0, after.len().cast_signed(), &Standard, 0).is_some_and(|(at, _)| at == 1)
        })
    };
    let kept = [true, false, false, false, false, false, false];
    let wide = [false, true, true, false, false, false, false];
    let small = [false, false, false, true, true, false, false];
    for literal in ["I", "I+x", r"\(?:I\|z\)", r"\(I\)\1", r"I\{2\}x", "II"] {
        assert_eq!(hits(literal, false), kept, "{literal} unibyte");
        assert_eq!(hits(literal, true), wide, "{literal}");
    }
    for multibyte in [false, true] {
        for set in ["[I]", "[H-J]", "[Iz]+x", r"\(?:[I]\|z\)"] { assert_eq!(hits(set, multibyte), wide, "{set}"); }
        for source in ["i", "[i]"] { assert_eq!(hits(source, multibyte), small, "{source}"); }
        // GNU's matcher agrees, though its fastmap keeps a search from the
        // unibyte letter (RX1).
        assert_eq!(hits("[^-Ix]", multibyte), wide.map(|hit| !hit));
    }
    assert_eq!(hits("\u{131}", true), wide);
}

/// Where a window lies in the whole text: its first gap is neither the
/// text's start nor a line's, and marks and tables are of the whole.
#[test]
fn a_window_knows_where_it_begins() {
    /// The word constituents end at 6.
    struct Halves;
    impl Tables for Halves {
        fn class(&self, table: u64, _: u32) -> SyntaxClass { if table == 0 { SyntaxClass::Word } else { SyntaxClass::Whitespace } }
        fn member(&self, _: u8, _: u32) -> bool { false }
        fn varies(&self) -> bool { true }
        fn run(&self, at: usize) -> Run {
            if at < 6 { Run { table: 0, start: 0, end: 6 } } else { Run { table: 1, start: 6, end: usize::MAX } }
        }
    }
    let facts = Facts::new(&Halves as &dyn Tables);
    let window = |base| Window { text: b"abc", stop: 3, more: false, base, facts: Some(&facts), mark: 5, quit: &|| false };
    for (source, whole, piece) in [(r"\`", Some(0), None), ("^", Some(0), None), (r"\=", None, Some(0)), (r"\s-", None, Some(1)), (r"\w\>", Some(2), Some(0))] {
        let pattern = regex_compile(source, false, false).unwrap();
        let find = |base| Search::default().find(&pattern, window(base), 0, 3).expect("an answer").map(|found| found.start);
        assert_eq!((find(0), find(5)), (whole, piece), "{source}");
        let back = |base| Search::default().find(&pattern, window(base), 2, 0).expect("an answer").map(|found| found.start);
        assert_eq!((back(0), back(5)), (whole, if source == r"\s-" { Some(2) } else { piece }), "{source} back");
    }
}

/// A host that tells of no stretch, or of another, stops no search: each is
/// one character's.
#[test]
fn a_stretch_that_misses_its_place_ends_the_search() {
    struct Lost(Run);
    impl Tables for Lost {
        fn class(&self, _: u64, code: u32) -> SyntaxClass { Standard.class(0, code) }
        fn member(&self, _: u8, _: u32) -> bool { false }
        fn varies(&self) -> bool { true }
        fn run(&self, _: usize) -> Run { self.0 }
    }
    let pattern = regex_compile(r"\s-+b", false, false).unwrap();
    for (start, end) in [(0, 0), (9, 9), (9, 3), (usize::MAX, usize::MAX)] {
        let table = Lost(Run { table: 0, start, end });
        assert_eq!(re_search(&pattern, b"aaaa  b", 0, 7, &table, 0).map(|(at, _)| at), Some(4), "{start} to {end}");
        assert_eq!(find_within(&pattern, b"aaaa  b", 6, -6, (7, false), &table, 0).expect("an answer").map(|(at, _)| at), Some(5), "{start} to {end} back");
    }
}
