//! Loops: GNU's rules for an iteration that matches empty, and long runs.
//!
//! GNU-pinned values below are GNU's `(and (string-match RE S) (match-data t))`
//! under the standard syntax table. `tools/regex_oracle.py` records them live.

use crate::engine::pattern::{MatchRegisters, regex_compile, register_position};
use crate::engine::run::{Recording, Stop};
use crate::engine::syntax::DefaultSyntaxLookup;
use crate::test_utils::{find, re_search, recording};

const WAYS: [Recording; 3] = [Recording::WHEN_BUSY, Recording::ALWAYS, Recording::TINY];

/// Registers as GNU's `(match-data t)` lists them for a match in TEXT, in
/// character positions, trailing unset groups dropped.
fn match_data(text: &[u8], registers: &MatchRegisters) -> Vec<i64> {
    let chars = |byte: i64| {
        let Ok(at) = usize::try_from(byte) else {
            return byte;
        };
        register_position(text[..at].iter().filter(|&&b| (b & 0xC0) != 0x80).count())
    };
    let mut data: Vec<i64> = registers
        .start
        .iter()
        .zip(&registers.end)
        .flat_map(|(&start, &end)| [chars(start), chars(end)])
        .collect();
    while data.len() > 2 && data[data.len() - 1] < 0 && data[data.len() - 2] < 0 {
        data.truncate(data.len() - 2);
    }
    data
}

/// The match data of a forward search, or why it gave up.
fn string_match(pattern: &str, text: &str) -> Result<Option<Vec<i64>>, Stop> {
    let compiled = regex_compile(pattern, false, false).expect("pattern compiles");
    let found = find(&compiled, text.as_bytes(), 0, text.len().cast_signed(), &DefaultSyntaxLookup, 0, false)?;
    Ok(found.map(|(_, regs)| match_data(text.as_bytes(), &regs)))
}

/// A capture inside a loop whose body can match empty: GNU runs ONE empty
/// iteration and keeps its registers (`CHECK_INFINITE_LOOP` jumps to the
/// exit only on the second empty pass).
const EMPTY_LOOP_CASES: &[(&str, &str, Option<&[i64]>)] = &[
    ("\\(a*\\)*b", "aab", Some(&[0, 3, 2, 2])),
    ("\\(a*\\)*", "aa", Some(&[0, 2, 2, 2])),
    ("\\(a*\\)*", "", Some(&[0, 0, 0, 0])),
    ("\\(a*\\)*", "b", Some(&[0, 0, 0, 0])),
    ("\\(a*\\)+b", "aab", Some(&[0, 3, 2, 2])),
    ("\\(a\\|\\)*b", "aab", Some(&[0, 3, 2, 2])),
    ("\\(a*\\)*\\(b\\)", "aab", Some(&[0, 3, 2, 2, 2, 3])),
    ("\\(?:\\(a\\)\\|b*\\)*c", "abc", Some(&[0, 3, 0, 1])),
    ("\\(a*?\\)*b", "aab", Some(&[0, 3, 2, 2])),
    ("\\(a*\\)*b", "aaaa", None),
    // The empty iteration ranks the loop's exit before its `a` arm.
    ("\\(?:\\|a\\)*\\(?:ab\\)?", "ab", Some(&[0, 2])),
    ("\\(?:\\|a\\)*\\(ab\\)?", "ab", Some(&[0, 2, 0, 2])),
    // Lazy loops over a body that can match empty.
    ("\\(?:a?\\)*?b", "aaaac", None),
    ("\\(?:a?\\)*?b", "c", None),
    ("\\(?:a?\\)*?b", "", None),
    ("\\(?:a?\\)*?b", "aaab", Some(&[0, 4])),
    ("\\(a\\|\\)+?x", "aaaay", None),
    ("\\(a\\|\\)+?x", "aaaax", Some(&[0, 5, 3, 4])),
    ("\\(a\\|\\)+?x", "x", Some(&[0, 1, 0, 0])),
    // regex-emacs.c: "We want (x?)*?y\1z to match both xxyz and xxyxz."
    ("\\(x?\\)*?y\\1z", "xxyz", Some(&[0, 4, 2, 2])),
    ("\\(x?\\)*?y\\1z", "xxyxz", Some(&[0, 5, 1, 2])),
    ("\\(?:a\\|\\)*?c", "aab", None),
    ("\\(\\(?:ab\\)?\\)*?\\(?:ab\\)c", "ababab", None),
    (
        "\\(\\(?:ab\\)?\\)*?\\(?:ab\\)c",
        "abababc",
        Some(&[0, 7, 2, 4]),
    ),
    ("\\(?:\\(a\\)?\\|b\\)+?\\'", "abba", Some(&[0, 4, 3, 4])),
    ("\\(?:\\(a\\)?\\|b\\)+?\\'", "abbac", Some(&[5, 5])),
    ("x\\(?:a*?\\)*?y", "xaaaz", None),
    ("x\\(?:a*?\\)*?y", "xaay", Some(&[0, 4])),
    ("\\(?:a?b?\\)*?c", "ababx", None),
];

#[test]
fn empty_iterations_follow_gnu() {
    for &(pattern, text, expected) in EMPTY_LOOP_CASES {
        for how in WAYS {
            let found = recording(how, || string_match(pattern, text));
            assert_eq!(found, Ok(expected.map(<[i64]>::to_vec)), "{how:?} {pattern:?} on {text:?}");
        }
    }
}

/// Where a loop last ran empty is forgotten when the loop around it enters
/// it again. GNU remembers, and ends these at 0, 4, 4 and 2
/// (ledger/divergences/RX2.md).
#[test]
fn a_loop_entered_again_begins_anew() {
    for (pattern, text, posix, expected) in [
        (r"\(\(^\)\(a\|\)*\)\{2\}", "a", false, &[0, 1, 0, 1, 0, 0, 1, 1][..]),
        (r"\(\(b*?\)*a?\(c\|\)\)\{3\}c", "bcac", false, &[0, 2, 0, 1, 1, 1, 1, 1]),
        (r"\(\(\(.*?\)*\|.b\)+\).a", "cbaa", false, &[0, 3, 0, 1, 1, 1, 1, 1]),
        (r"\(\(c\{,\}\|ab\)\{,2\}\2\)*", "abc", true, &[0, 3, 3, 3, 3, 3]),
    ] {
        let compiled = regex_compile(pattern, posix, false).expect("pattern compiles");
        for how in WAYS {
            let found = recording(how, || re_search(&compiled, text.as_bytes(), 0, text.len().cast_signed(), &DefaultSyntaxLookup, 0));
            let data = match_data(text.as_bytes(), &found.expect("a match").1);
            assert_eq!(data, expected, "{how:?} {pattern:?} on {text:?}");
        }
    }
}

/// GNU answers these over 400,000 characters, since such a loop leaves one
/// choice behind, not one per character.
#[test]
fn a_last_loop_matches_a_long_run() {
    let spaces = " ".repeat(400_000);
    let mixed = " \t\n\r".repeat(100_000);
    for (pattern, text) in [("[ \t\n\r]+", &mixed), (" +", &spaces), ("x* *", &spaces), ("[ ]+", &spaces), ("[^a]+", &spaces), (".+", &spaces)] {
        assert_eq!(string_match(pattern, text), Ok(Some(vec![0, 400_000])), "{pattern:?}");
    }
}

/// GNU's failure stack overflows on these, or it runs for minutes. Here
/// they are answered.
#[test]
fn searches_gnu_gives_up_are_answered() {
    let pairs = "ab".repeat(150_000);
    let run = "a".repeat(400_000);
    for (pattern, text, expected) in [
        ("\\(?:a\\|b\\)*c", &pairs, None),
        ("x\\(?:a\\|b\\)*c", &format!("x{pairs}"), None),
        ("x\\(?:a\\|b\\)*c", &format!("x{pairs}c"), Some(vec![0, 300_002])),
        ("[ ]+\\b", &" ".repeat(400_000), Some(vec![0, 400_000])),
        ("a*a*a*b", &run, None),
        ("\\w[a-z]+!", &run, None),
        ("\\w\\([a-z]+\\)!", &format!("{run} aa!"), Some(vec![400_001, 400_004, 400_002, 400_003])),
    ] {
        assert_eq!(string_match(pattern, text), Ok(expected), "{pattern:?}");
    }
}

/// A loop that must keep a choice per iteration runs out of room at a fixed
/// size, and says so as GNU does.
#[test]
fn a_full_stack_is_an_error() {
    let text = "ab".repeat(2_000_000);
    assert_eq!(string_match("\\(\\(a\\|b\\|ab\\)\\)*\\2c", &text), Err(Stop::GaveUp("Stack overflow in regexp matcher")));
}
