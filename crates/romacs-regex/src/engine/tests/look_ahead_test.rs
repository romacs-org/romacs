//! Where a scan that only asks whether there is a match hands over: at the
//! ends of what it may read, to attempts, and to lockstep.
use crate::engine::facts::{Run, Tables};
use crate::engine::pattern::{CompiledPattern, regex_compile};
use crate::engine::run::Stop;
use crate::engine::search::{Search, Window};
use crate::standard::Standard;
use crate::syntax_class::SyntaxClass;
use crate::test_utils::{by, find_within, lab};

/// Paths that no filter tells to fail: with none allowed to attempts, a scan
/// follows them. Before `q` or REST.
fn busy(rest: &str) -> String {
    format!(r"\(?:a\|a\)*\(?:a\|a\)*q\|{rest}")
}

/// Where TEXT has a match from 0 to LAST that ends by STOP, by a scan and
/// lockstep, and with STATES.
fn first(pattern: &CompiledPattern, text: &[u8], last: usize, stop: usize, states: Option<usize>) -> Option<usize> {
    found(pattern, text, (last, stop, 0), &Standard, (Some(0), states))
}

fn found(pattern: &CompiledPattern, text: &[u8], (last, stop, mark): (usize, usize, usize), tables: &dyn Tables, how: (Option<u64>, Option<usize>)) -> Option<usize> {
    by(how, || find_within(pattern, text, 0, last.cast_signed(), (stop, false), tables, mark)).expect("an answer").map(|(start, _)| start)
}

/// Tells of the syntax of one byte at a time.
struct Short;

impl Tables for Short {
    fn class(&self, table: u64, code: u32) -> SyntaxClass {
        Standard.class(table, code)
    }

    fn member(&self, set: u8, code: u32) -> bool {
        Standard.member(set, code)
    }

    fn varies(&self) -> bool {
        true
    }

    fn run(&self, at: usize) -> Run {
        Run { table: 0, start: at, end: at + 1 }
    }
}

/// A scan reads up to the last start, the end, the caller's mark or that of a
/// table, and so many bytes at a time. Where that cuts a character it must not
/// take the first byte for a raw one, though it has just seen that.
#[test]
fn a_character_cut_where_a_scan_pauses_is_read_whole() {
    // Raw bytes as Emacs holds them, each what the character begins with.
    for (raw, wide) in [(&b"\xC1\x83"[..], "é"), (b"\xC1\xA2", "\u{20ac}"), (b"\xC1\xA3", "\u{3042}"), (b"\xC1\xB0", "\u{1f600}")] {
        for source in [wide, &format!("{wide}\\w*z"), &format!("\\w?{wide}\\=")] {
            let pattern = regex_compile(&busy(source), false, false).expect("compiles");
            for between in (1..12).chain(4070..4100) {
                let mut text = [b"a".repeat(20), raw.to_vec(), b"a".repeat(between)].concat();
                let at = text.len();
                text.extend_from_slice(wide.as_bytes());
                let whole = text.len();
                text.extend_from_slice(b"az");
                let ends = [(whole + 2, whole + 2), (at, whole + 2), (whole, whole + 2), (at, whole), (at + 1, whole)];
                let short = if between < 12 { ends.len() } else { 1 };
                for ((last, stop), tables) in ends[..short].iter().flat_map(|&end| [(end, &Standard as &dyn Tables), (end, &Short)]) {
                    let [scan, paths] = [None, Some(0)].map(|states| found(&pattern, &text, (last, stop, whole), tables, (Some(0), states)));
                    let told = format!("{source} after {between} a, at {at}, to {last}, stop {stop}");
                    assert_eq!(scan, paths, "{told}");
                    assert!(stop < whole + 2 || scan.is_some(), "{told}");
                }
            }
        }
    }
}

/// A scan passes eight characters at once where they change nothing. What the
/// last of them tells the next may still differ.
#[test]
fn a_mark_after_a_quiet_run_is_seen() {
    for (source, letter) in [(r"\<foo", "w"), (r"\bfoo", "w"), (r"\_<foo", "_"), (r"\Bfoo", "w"), ("^foo", "\n")] {
        let pattern = regex_compile(&busy(source), false, false).expect("compiles");
        for (quiet, run) in (4..16).flat_map(|quiet| (1..20).map(move |run| (quiet, run))) {
            // From `a` on it is scanned, and each step of the run known by then.
            let text = format!("a {letter} {letter}{letter} {}{}foo foo", " ".repeat(quiet), letter.repeat(run));
            let [scan, paths] = [None, Some(0)].map(|states| first(&pattern, text.as_bytes(), text.len(), text.len(), states));
            assert_eq!(scan, paths, "{source} on {text:?}");
        }
    }
}

/// Six tables, each for eight bytes at a time: one more has words, and one
/// more punctuation, than a scan remembers.
struct Many;

impl Tables for Many {
    fn class(&self, table: u64, _: u32) -> SyntaxClass {
        [SyntaxClass::Whitespace, SyntaxClass::Symbol, SyntaxClass::Whitespace, SyntaxClass::Symbol, SyntaxClass::Word, SyntaxClass::Punctuation][usize::try_from(table).expect("one of six")]
    }

    fn member(&self, set: u8, code: u32) -> bool {
        Standard.member(set, code)
    }

    fn varies(&self) -> bool {
        true
    }

    fn run(&self, at: usize) -> Run {
        Run { table: (at / 8 % 6) as u64, start: at / 8 * 8, end: at / 8 * 8 + 8 }
    }
}

#[test]
fn a_character_is_asked_about_in_each_table() {
    for letter in ["b", "λ"] {
        let text = format!("aa{}", letter.repeat(198 / letter.len()));
        // The last byte of the first of the two characters.
        for (source, last) in [(r"\sw\s.", 39), (r"\s.\s-", 47), (r"\s-\s_", 7), (r"\s_\sw", 31), (r"\s.\s_", usize::MAX)] {
            let pattern = regex_compile(&busy(source), false, false).expect("compiles");
            for states in [None, Some(0)] {
                let at = Some(last).filter(|&last| last < 200).map(|last| last + 1 - letter.len());
                assert_eq!(found(&pattern, text.as_bytes(), (200, 200, 0), &Many, (Some(0), states)), at, "{source} on {letter} {states:?}");
            }
        }
    }
}

/// What is known of one character holds for no other whose code or bytes are
/// the same in part.
#[test]
fn characters_alike_in_part_are_told_apart() {
    for (one, other) in [('é', 'ө'), ('é', 'ǩ'), ('é', '\u{2e9}'), ('é', '\u{10e9}'), ('é', '\u{100e9}'), ('\u{100e9}', '\u{4e9}')] {
        for (one, other) in [(one, other), (other, one)] {
            let pattern = regex_compile(&busy(&format!("[{other}\n]z")), false, false).expect("compiles");
            let before = format!("{one}z").repeat(3);
            let text = format!("{before}{other}z");
            assert_eq!(first(&pattern, text.as_bytes(), text.len(), text.len(), None), Some(before.len()), "{one} {other}");
        }
    }
}

/// Nor do characters of many scripts, each as far into its page, share one.
#[test]
fn many_pages_are_told_apart() {
    let letters: Vec<_> = (0..40).filter_map(|n| char::from_u32(0x3055 + 512 * n)).collect();
    // All are known before the first of them counts.
    let known: String = std::iter::once('a').chain(letters.iter().copied()).collect();
    let text: String = known.chars().chain(letters.iter().flat_map(|&letter| [letter, 'z'])).collect();
    for (n, letter) in letters.iter().enumerate() {
        let pattern = regex_compile(&busy(&format!("[{letter}\n]z")), false, false).expect("compiles");
        assert_eq!(first(&pattern, text.as_bytes(), text.len(), text.len(), None), Some(known.len() + 4 * n), "{letter}");
    }
}

/// Half the starts at a time are asked about: the one between the halves is
/// of one of them.
#[test]
fn a_start_between_two_halves_is_asked_about() {
    let n = 5000;
    for letter in ["x", "é"] {
        let pattern = regex_compile(&busy(&format!("{letter}b*;")), false, false).expect("compiles");
        for before in n - 6..n + 6 {
            let text = format!("{}{letter}{};cc", "a".repeat(before), "b".repeat(2 * n - before));
            assert_eq!(first(&pattern, text.as_bytes(), text.len(), text.len(), None), Some(before), "{letter} after {before}");
        }
    }
}

/// Where half the starts need the text to come, the next window looks at all
/// of them: how far that half came says nothing of the others.
#[test]
fn a_half_that_needs_more_text_leaves_the_others() {
    let text = format!("x{}by{}\n", "a".repeat(5000), "a".repeat(2500));
    let pattern = regex_compile("x[^\n]*!\\|by", false, false).expect("compiles");
    let mut search = Search::default();
    search.matcher().allowance = Some(0);
    let window = |stop| Window { text: &text.as_bytes()[..stop], stop, more: stop < text.len(), base: 0, facts: None, mark: 0, quit: &|| false };
    assert!(matches!(search.find(&pattern, window(7000), 0, 7000), Err(Stop::More(0))));
    let found = search.find(&pattern, window(text.len()), 0, text.len()).expect("an answer");
    assert_eq!(found.map(|found| found.start), Some(5001));
}

/// A search may name a last start past the end of what it may read.
#[test]
fn no_start_is_looked_for_past_the_stop() {
    let text = [b"a".repeat(20), b"c".repeat(300), b"\n".to_vec(), b"c".repeat(99)].concat();
    let pattern = regex_compile(&busy("b\\|$"), false, false).expect("compiles");
    for states in [None, Some(0)] {
        assert_eq!(first(&pattern, &text, 400, 320, states), Some(320), "{states:?}");
        assert_eq!(first(&pattern, &text, 400, 330, states), Some(320), "{states:?}");
    }
}

/// What a pattern of thousands of classes asks of one character, and what it
/// takes to begin with a long one, are done in pieces.
#[test]
fn a_scan_that_asks_much_hears_a_quit() {
    // Each a union of four.
    let classes: Vec<_> = ('\u{5000}'..).take(1000).map(|c| format!(r"\(?:[{c}\n]\|\s-\|\s_\|\cg\)q")).collect();
    let long: String = ('a'..='z').cycle().take(15_000).collect();
    let places = r"\b\B".repeat(16_000);
    // Each character is a new one.
    let text: String = ('\u{6000}'..).take(60).collect();
    // With as many instructions as there may be, and then a long literal.
    for source in [classes.join(r"\|"), places + &long] {
        let pattern = regex_compile(&busy(&source), false, false).expect("compiles");
        assert_eq!(first(&pattern, text.as_bytes(), text.len(), text.len(), None), None);
    }
}

/// The work of a search of TEXT, with a scan or not.
fn work(source: &str, text: &str, forward: bool, states: Option<usize>) -> u64 {
    let pattern = regex_compile(source, false, false).expect("compiles");
    let (start, range) = if forward { (0, text.len().cast_signed()) } else { (text.len(), -text.len().cast_signed()) };
    lab(|lab| lab.states = states, || {
        assert!(matches!(find_within(&pattern, text.as_bytes(), start, range, (text.len(), false), &Standard, 0), Ok(Some(_))));
    }).1.work
}

/// A match there is costs a scan a few texts, and no attempts for what the
/// scan has read.
#[test]
fn a_scan_that_sees_a_match_adds_little() {
    for n in [1 << 16, 1 << 18] {
        // Each `a` more doubles what an attempt does.
        let (slow, dear, quiet) = (r"\(?:a\|aa\)*?q\|a+b[^x]*x", "a".repeat(40), "c".repeat(n));
        for (source, text, forward) in [
            (slow, format!("{dear}b{quiet}x"), true), (slow, format!("{dear}{quiet}{dear}bx"), true),
            (r"xa+c\|a*a*a*q", format!("x{}c", "a".repeat(n)), false),
        ] {
            let [with, without] = [None, Some(0)].map(|states| work(source, &text, forward, states));
            assert!(with <= without + 6 * n as u64, "{source} on {n}: {} a byte, {} without", with / n as u64, without / n as u64);
        }
    }
}

/// With a path under way from each start, a scan alone cannot tell where the
/// match starts that it sees far on. It asks again of half the starts.
#[test]
fn the_way_to_a_start_far_on_is_scanned() {
    let n = 1 << 18;
    for (source, text) in [(r"\(^\|[^\\]\)\(\\\\\)*\(\\\)$", "ab c".repeat(n / 4) + "\\\n"), (r"\(?:a\|a\)*q\|[^x]b[^;]*;", "a".repeat(n) + "ba;")] {
        let work = work(source, &text, true, None);
        assert!(work <= 4 * n as u64, "{source}: {} a byte", work / n as u64);
    }
}

/// Where no path is under way, the place to go on from is near the end of the
/// window, not where the scan began.
#[test]
fn a_quiet_text_lets_the_window_move_on() {
    let pattern = regex_compile(&busy("bb"), false, false).expect("compiles");
    // A path is under way at the end, or there would be no more to ask for.
    let text = "aac é".repeat(4000) + "aa";
    let mut search = Search::default();
    search.matcher().allowance = Some(0);
    let window = Window { text: text.as_bytes(), stop: text.len(), more: true, base: 0, facts: None, mark: 0, quit: &|| false };
    let answer = search.find(&pattern, window, 0, text.len());
    assert!(matches!(answer, Err(Stop::More(at)) if at + 8 > text.len() && text.is_char_boundary(at)), "{answer:?} of {}", text.len());
}
