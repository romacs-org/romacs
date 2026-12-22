//! Loops: GNU's rules for an iteration that matches empty, long runs, and
//! that recording failures changes no answer.
//!
//! GNU-pinned values below are GNU's `(and (string-match RE S) (match-data t))`
//! under the standard syntax table. `tools/regex_oracle.py` records them live.

use crate::engine::pattern::{CompiledPattern, MatchRegisters, regex_compile, register_position};
use crate::engine::run::Recording;
use crate::engine::search::{re_match, re_search};
use crate::engine::syntax::DefaultSyntaxLookup;
use crate::take_matcher_error;
use crate::test_utils::{Rng, every_start, recording};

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
fn string_match(pattern: &str, text: &str) -> Result<Option<Vec<i64>>, &'static str> {
    let compiled = regex_compile(pattern, false, false).expect("pattern compiles");
    let found = re_search(&compiled, text.as_bytes(), 0, text.len().cast_signed(), &DefaultSyntaxLookup, 0);
    take_matcher_error().map_or(Ok(found.map(|(_, regs)| match_data(text.as_bytes(), &regs))), Err)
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
    assert_eq!(string_match("\\(\\(a\\|b\\|ab\\)\\)*\\2c", &text), Err("Stack overflow in regexp matcher"));
}

const ATOMS: &[&str] = &[
    "a",
    "b",
    "ab",
    ".",
    "[ab]",
    "[^a]",
    "\\w",
    "\\W",
    "\\s-",
    "\\S-",
    "\\sw",
    "é",
    "\\b",
    "\\B",
    "\\<",
    "\\>",
    "\\_<",
    "\\_>",
    "^",
    "$",
    "\\`",
    "\\'",
    "\\=",
    "\\cl",
    "[[:alpha:]]",
    "_",
];
const QUANTIFIERS: &[&str] = &["", "", "", "*", "+", "?", "*?", "+?", "??", "\\{0,2\\}", "\\{2,3\\}"];

fn gen_pattern(rng: &mut Rng, depth: usize) -> String {
    let mut out = String::new();
    let terms = 1 + rng.below(3);
    for _ in 0..terms {
        if depth > 0 && rng.below(3) == 0 {
            out.push_str(rng.pick(&["\\(", "\\(?:"]));
            let arms = 1 + rng.below(3);
            for arm in 0..arms {
                if arm > 0 {
                    out.push_str("\\|");
                }
                // An empty arm makes the group nullable.
                if rng.below(5) != 0 {
                    out.push_str(&gen_pattern(rng, depth - 1));
                }
            }
            out.push_str("\\)");
        } else {
            out.push_str(rng.pick(ATOMS));
        }
        out.push_str(rng.pick(QUANTIFIERS));
    }
    out
}

fn gen_text(rng: &mut Rng, max_len: usize) -> Vec<u8> {
    let mut text = String::new();
    for _ in 0..rng.below(max_len + 1) {
        text.push_str(rng.pick(&["a", "a", "b", " ", "\n", "é", "_", "-"]));
    }
    text.into_bytes()
}

fn char_boundaries(text: &[u8]) -> Vec<usize> {
    (0..=text.len())
        .filter(|&i| i == text.len() || (text[i] & 0xC0) != 0x80)
        .collect()
}

/// Over random patterns with nested, nullable, lazy and counted loops,
/// alternations with empty arms, every assertion, syntax and category
/// classes, POSIX matching, multibyte text and case folding: a search
/// answers alike whatever it records and whatever starts it passes over, in
/// both directions, and so does a match at each position.
#[test]
fn recording_and_filters_change_no_answer() {
    let mut rng = Rng(0x5105_2026_1018);
    let (mut compared, mut unsettled) = (0, 0);
    for case in 0..40_000 {
        let source = gen_pattern(&mut rng, 2);
        let (fold, posix) = (rng.below(4) == 0, rng.below(8) == 0);
        let Ok(pattern) = regex_compile(&source, posix, fold) else { continue };
        let text = gen_text(&mut rng, 10);
        let bounds = char_boundaries(&text);
        let [start, stop, point] = std::array::from_fn(|_| bounds[rng.below(bounds.len())]);
        let run = || answers(&pattern, &text, start, stop, point);
        let expected = recording(Recording::NEVER, || every_start(run));
        if expected.is_err() {
            unsettled += 1;
            continue;
        }
        for how in WAYS {
            assert_eq!(
                recording(how, run),
                expected,
                "case {case}: {source:?} (fold {fold}, posix {posix}) {how:?} on {:?} from {start} to {stop}, point {point}",
                String::from_utf8_lossy(&text)
            );
        }
        compared += 1;
    }
    assert!(compared > 20_000 && unsettled * 50 < compared, "{compared} compared, {unsettled} too long without a record");
}

type Answer = Option<(usize, MatchRegisters)>;

fn answers(pattern: &CompiledPattern, text: &[u8], start: usize, stop: usize, point: usize) -> Result<[Answer; 3], &'static str> {
    let syntax = &DefaultSyntaxLookup;
    let settled = |answer: Answer| take_matcher_error().map_or(Ok(answer), Err);
    Ok([
        settled(re_search(pattern, text, start, stop.cast_signed() - start.cast_signed(), syntax, point))?,
        settled(re_search(pattern, text, start, -start.cast_signed(), syntax, point))?,
        settled(re_match(pattern, text, start, text.len(), syntax, point))?,
    ])
}
