//! The host boundary itself: what the engine reads through `host`,
//! `SyntaxLookup`, and `CaseTable`.

use crate::CaseTable;
use crate::SyntaxClass;
use crate::engine::pattern::regex_compile;
use crate::engine::search::re_search;
use crate::engine::syntax::{DefaultSyntaxLookup, SyntaxLookup, default_char_has_category};
use crate::engine::translate::CaseTranslation;
use crate::host;
use std::cell::Cell;

/// C-g stops a long search wherever it is, forward and backward, and the
/// search reports no error of its own.
#[test]
fn a_quit_stops_a_long_search_soon() {
    thread_local! {
        static LEFT: Cell<u32> = const { Cell::new(0) };
        static AFTER: Cell<u32> = const { Cell::new(0) };
    }
    let compiled = regex_compile(r"\(\(a*\)*\)*b", false, false).unwrap();
    let text = "a".repeat(200_000);
    let size = text.len().cast_signed();
    let previous = host::set_quit_probe(Some(|| {
        if LEFT.get() == 0 { AFTER.set(AFTER.get() + 1); return true; }
        LEFT.set(LEFT.get() - 1);
        false
    }));
    let mut seen = Vec::new();
    for (start, range) in [(0, size), (text.len(), -size)] {
        for left in [0, 1, 5] {
            LEFT.set(left);
            AFTER.set(0);
            let found = re_search(&compiled, text.as_bytes(), start, range, &DefaultSyntaxLookup, 0);
            seen.push((found, AFTER.get(), crate::take_matcher_error()));
        }
    }
    let _ = host::set_quit_probe(previous);
    assert!(seen.iter().all(|seen| *seen == (None, 1, None)), "{seen:?}");
}

/// A thread without a probe, or with no quit pending, runs to the answer.
#[test]
fn a_probe_with_no_quit_pending_changes_nothing() {
    let compiled = regex_compile("a*a*a*ab", false, false).unwrap();
    let text = format!("{}cab", "a".repeat(2000));
    for probe in [None, Some((|| false) as fn() -> bool)] {
        let previous = host::set_quit_probe(probe);
        let found = re_search(&compiled, text.as_bytes(), 0, text.len().cast_signed(), &DefaultSyntaxLookup, 0);
        let _ = host::set_quit_probe(previous);
        assert_eq!(found.map(|(at, _)| at), Some(2001));
    }
}

/// A lookup over a mutable host table: `x` is a word constituent or not.
struct MutableLookup {
    x_is_word: Cell<bool>,
}

impl SyntaxLookup for MutableLookup {
    fn char_syntax(&self, c: char) -> SyntaxClass {
        if c == 'x' {
            if self.x_is_word.get() {
                SyntaxClass::Word
            } else {
                SyntaxClass::Punctuation
            }
        } else {
            crate::standard_syntax_class_for_char(c)
        }
    }

    fn char_has_category(&self, c: char, cat: u8) -> bool {
        default_char_has_category(c, cat)
    }

    fn position_dependent(&self) -> bool {
        false
    }
}

/// A compiled pattern keeps no answer of the host's tables.
#[test]
fn a_pattern_reading_the_lookup_follows_the_host_table() {
    let lookup = MutableLookup { x_is_word: Cell::new(false) };
    let compiled = regex_compile("\\sw+;", false, false).unwrap();
    let run = || re_search(&compiled, b"x;", 0, 2, &lookup, 0).map(|(at, _)| at);
    assert_eq!(run(), None, "x is punctuation: no word run");
    lookup.x_is_word.set(true);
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
    let compiled = crate::regex_compile_lisp_with_translation(&source, false, Some(table)).unwrap();
    for (text, at) in [("x\u{416}~\u{e9}", Some(1)), ("\u{436} e", Some(0)), ("\u{436} E", None)] {
        let found = re_search(&compiled, text.as_bytes(), 0, text.len().cast_signed(), &DefaultSyntaxLookup, 0);
        assert_eq!(found.map(|(at, _)| at), at, "{text:?}");
    }
}
