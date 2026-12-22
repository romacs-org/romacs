//! Backward searches: starts passed over, the bounds of a search and its
//! matches, and the tighter bound for a pattern that ends at point.

use crate::engine::pattern::{regex_compile, register_position};
use crate::engine::syntax::{DefaultSyntaxLookup, SyntaxLookup};
use crate::test_utils::{attempts, every_start, find_within, re_match, re_search};
use crate::syntax_class::SyntaxClass;

const COMMENT_END: &str = "\\(?:[ \t]*\\(\\s>\\|\n\\)\\)\\=";

/// The bound is what the longest match can span: a first loop does not
/// count, since a match can as well begin after it.
#[test]
fn backward_point_limit_needs_an_end_at_point_and_a_longest_match() {
    let limit = |source: &str, origin: usize, limit: usize, point: usize| {
        regex_compile(source, false, false).unwrap().backward_point_limit(origin, limit, point)
    };
    let point = 130_000;
    assert_eq!(limit(COMMENT_END, point, 0, point), Some(point - 5));
    assert_eq!(limit(COMMENT_END, point, point - 1, point), None);
    assert_eq!(limit(COMMENT_END, point - 1, 0, point), None);
    assert_eq!(limit(COMMENT_END, point, 0, usize::MAX), None);
    for (source, chars) in [(r"a*b\=", 1), (r"\s-*\s>\=", 1), (r"a+b\=", 2), (r"x\{1,2\}\=", 2), (r"[^a]*xy\=", 2)] {
        assert_eq!(limit(source, point, 0, point), Some(point - 5 * chars), "{source:?}");
    }
    for source in [r"a\|b\=", r"x\=?", r"x\=y", r"a*b*c\=", r"a*a+\=", r"\(x\)\1\=", r"\(ab\)*\=", r"[ ]*\|a\=", "x"] {
        assert_eq!(limit(source, 100, 0, 100), None, "{source:?}");
    }
}

#[test]
fn backward_point_limit_keeps_the_rightmost_match_and_captures() {
    let cases: &[(&str, &[u8])] = &[
        (COMMENT_END, b"a"),
        (COMMENT_END, b"   "),
        (COMMENT_END, b"\t  \n"),
        (r"a*\(a\|Aa\)\=", b"aaaA"),
        (r"x*\(é\)\=", "xxxé".as_bytes()),
        (r"\(.\)\=", b"\xf8\x88\x80\x80\x80"),
        (r"\(.\)?\=", b""),
        (r" *\b\(a\)\=", b"     a"),
        (r"\=", b""),
    ];
    for &(source, tail) in cases {
        let mut text = vec![b'x'; 80];
        text.extend_from_slice(tail);
        let point = text.len();
        for (posix, fold, multibyte) in [
            (false, false, true),
            (true, true, true),
            (false, true, false),
        ] {
            let mut pattern = regex_compile(source, posix, fold).unwrap();
            pattern.set_target_multibyte(multibyte);
            let low = pattern
                .backward_point_limit(point, 0, point)
                .unwrap();
            let search = |start: usize| {
                let range = -(point - start).cast_signed();
                re_search(&pattern, &text, point, range, &DefaultSyntaxLookup, point)
            };
            assert_eq!(search(low), search(0), "{source:?} on {tail:?}");
        }
    }
}

#[test]
fn backward_point_limit_reads_syntax_properties() {
    let mut text = vec![b'x'; 20_000];
    text.extend_from_slice(b" \t!");
    let point = text.len();
    let syntax = OverrideAt { pos: point - 1, class: SyntaxClass::EndComment };
    let pattern = regex_compile(COMMENT_END, false, true).unwrap();
    let low = pattern.backward_point_limit(point, 0, point).unwrap();
    let search = |low: usize| re_search(&pattern, &text, point, -(point - low).cast_signed(), &syntax, point);
    let found = search(low);
    assert_eq!(found, search(0));
    let (start, regs) = found.unwrap();
    assert_eq!((start, regs.start[1], regs.end[1]), (point - 1, register_position(point - 1), register_position(point)));
}

#[test]
fn a_backward_search_agrees_with_every_start() {
    let cases = [
        ("\\(a*\\)*", "aba"),
        ("\\(a*\\)*b", "xxaabaaa"),
        ("\\(aba\\|ab\\)*c", "aababacabab"),
        (".*needle", "aaaaaaa\nbbbbb needle cccc\ndddddd\n"),
        ("\\(a+\\)b\\(c*\\)", "xxaaabccyyabz"),
        ("[ \t]+bar", "   \t  foo    bar   \t  "),
        ("^\\s([a-z]+", "(first\n  (indented\n(second\n"),
        ("\\<word\\>", "sword wordy word! word"),
        ("\\(ab\\|a\\)*c", "ababacabab"),
    ];
    for (src, text) in cases {
        let pat = regex_compile(src, false, false).unwrap();
        let bytes = text.as_bytes();
        for start in 0..=bytes.len() {
            for len in [0, 3, start] {
                let range = -len.min(start).cast_signed();
let search = || re_search(&pat, bytes, start, range, &DefaultSyntaxLookup, start);
                assert_eq!(search(), every_start(search), "{src:?} start={start} range={range}");
            }
        }
    }
}

#[test]
fn a_bounded_search_agrees_with_exhaustive_re_match() {
    let patterns = ["foobar", "^\\s(", "a+b", ".*foo", "\\bbar\\b", "\\`xx"];
    let text = b"xx\n  (foo) foobar aaab\n(bar baz) foobar\n";
    for src in patterns {
        for fold in [false, true] {
            let pat = regex_compile(src, false, fold).unwrap();
            for stop in [0, 12, 24, text.len()] {
                for start in [0, stop / 2, stop] {
                    for lo in [0, start / 2, start] {
                        let range = -(start - lo).cast_signed();
                        let expected = (lo..=start).rev().find_map(|c| {
                            re_match(&pat, text, c, stop, &DefaultSyntaxLookup, stop)
                                .map(|(_, r)| (c, r))
                        });
                        let search = || {
                            find_within(
                                &pat,
                                text,
                                start,
                                range,
                                (stop, false),
                                &DefaultSyntaxLookup,
                                stop,
                            )
                            .expect("an answer")
                        };
                        assert_eq!(search(), expected, "{src:?} fold={fold} lo={lo} start={start} stop={stop}");
                    }
                }
            }
        }
    }
}

#[test]
fn bounded_literal_extends_past_last_candidate() {
    let pat = regex_compile("foobar", false, false).unwrap();
    let text = b"xxfoobar";
    // Exercise both the cached required byte and the literal scanners.
    for (start, range) in [(1, 1), (2, -2), (2, 0)] {
        let search =
            |stop| find_within(&pat, text, start, range, (stop, false), &DefaultSyntaxLookup, stop).expect("an answer");
        assert_eq!(search(7), None);
        let found = search(8).map(|(pos, regs)| (pos, regs.end[0]));
        assert_eq!(found, Some((2, 8)), "start={start} range={range}");
    }
}

/// The standard table but for one position.
struct OverrideAt {
    pos: usize,
    class: SyntaxClass,
}

impl SyntaxLookup for OverrideAt {
    fn char_syntax(&self, c: char) -> SyntaxClass {
        DefaultSyntaxLookup.char_syntax(c)
    }
    fn char_syntax_at(&self, c: char, input_pos: usize) -> SyntaxClass {
        if input_pos == self.pos {
            self.class
        } else {
            DefaultSyntaxLookup.char_syntax(c)
        }
    }
    fn char_has_category(&self, c: char, cat: u8) -> bool {
        DefaultSyntaxLookup.char_has_category(c, cat)
    }
    fn position_dependent(&self) -> bool {
        true
    }
    fn plain_syntax_until(&self, pos: usize) -> usize {
        if pos <= self.pos {
            self.pos
        } else {
            usize::MAX
        }
    }
}

#[test]
fn backward_syntax_lead_honors_property_right_at_start() {
    let mut text = String::new();
    for _ in 0..80 {
        text.push_str("    \n");
    }
    let start = text.len();
    text.push_str(" tail\n");
    let bytes = text.as_bytes();
    let lookup = OverrideAt {
        pos: start,
        class: SyntaxClass::Word,
    };
    for src in ["\\sw", "^\\sw"] {
        let pat = regex_compile(src, false, false).unwrap();
        let found = find_within(
            &pat,
            bytes,
            start,
            -start.cast_signed(),
            (bytes.len(), false),
            &lookup,
            bytes.len(),
        )
        .expect("an answer");
        assert_eq!(
            found.map(|(p, r)| (p, r.start[0], r.end[0])),
            Some((
                start,
                register_position(start),
                register_position(start + 1)
            )),
            "{src}"
        );
    }
}

/// A backward search tries only where its literal starts.
#[test]
fn a_backward_literal_is_tried_where_it_is() {
    let pattern = regex_compile("defmacro", false, false).unwrap();
    let text = format!("(defmacro one) {}", "(defun d) ".repeat(40));
    let search = || re_search(&pattern, text.as_bytes(), text.len(), -text.len().cast_signed(), &DefaultSyntaxLookup, 0);
    let (found, tried) = attempts(search);
    assert_eq!(found.map(|(at, regs)| (at, regs.end[0])), Some((1, 9)));
    assert_eq!(tried, 1);
}
