//! What each construct of the syntax matches.

use crate::SyntaxClass;
use crate::case_table::EmacsStr;
use crate::engine::pattern::{CompiledPattern, regex_compile, regex_compile_lisp};
use crate::engine::syntax::{DefaultSyntaxLookup, SyntaxLookup};
use crate::test_utils::{re_match, re_search};
use smallvec::SmallVec;

type MatchSnapshot = Option<(usize, SmallVec<[i64; 8]>, SmallVec<[i64; 8]>)>;
type BoundaryOracle = fn(bool, bool, bool) -> bool;
type CharPredicate = fn(char) -> bool;

struct MatchCase(&'static str, &'static str, usize, Option<&'static [(i64, i64)]>);
struct SpanCase(&'static str, &'static str, Option<(usize, i64)>);

fn char_positions(text: &str) -> Vec<usize> {
    text.char_indices().map(|(pos, _)| pos).chain(std::iter::once(text.len())).collect()
}

fn search_snapshot(compiled: &CompiledPattern, text: &[u8], start: usize, range: isize, point: usize) -> MatchSnapshot {
    re_search(compiled, text, start, range, &DefaultSyntaxLookup, point).map(|(p, r)| (p, r.start, r.end))
}

fn match_snapshot(compiled: &CompiledPattern, text: &[u8], pos: usize, stop: usize, point: usize) -> MatchSnapshot {
    re_match(compiled, text, pos, stop, &DefaultSyntaxLookup, point).map(|(e, r)| (e, r.start, r.end))
}

fn search_span(pattern: &str, text: &str) -> Option<(usize, i64)> {
    let compiled = regex_compile(pattern, false, false).unwrap_or_else(|e| panic!("compile {pattern:?}: {e:?}"));
    re_search(&compiled, text.as_bytes(), 0, text.len().cast_signed(), &DefaultSyntaxLookup, 0)
        .map(|(pos, regs)| (pos, regs.end[0]))
}

fn search_emacs_multibyte(pattern: &[u8], text: &[u8]) -> Option<usize> {
    let compiled = regex_compile_lisp(&EmacsStr::multibyte(pattern), false, false).unwrap();
    re_search(&compiled, text, 0, text.len().cast_signed(), &DefaultSyntaxLookup, 0).map(|(at, _)| at)
}

fn snapshot_from_groups(groups: &[(i64, i64)]) -> (usize, SmallVec<[i64; 8]>, SmallVec<[i64; 8]>) {
    let start = usize::try_from(groups[0].0).expect("non-negative match start");
    (start, groups.iter().map(|&(s, _)| s).collect(), groups.iter().map(|&(_, e)| e).collect())
}

#[test]
fn bounded_search_view_one_character_context_agrees_with_full_text() {
    let texts = ["", "aaTAIL", "aa TAIL", "a_a\nTAIL", "a\n\nz\n", "é中日\nZ"];
    let patterns = [
        "", "a", "a$", "a\\'", "\\`", "\\'", "^", "$", "\\b", "\\B", "\\<", "\\>", "\\_<", "\\_>",
        "a.*", "a.*?", "a?", ".*a$", "\\(a\\)\\1", "\\(a\\|aa\\)", "\\(.*\\)$", "中\\b",
        "[[:word:]]+",
    ];
    for text in texts {
        let positions = char_positions(text);
        for pattern in patterns {
            for case_fold in [false, true] {
                for posix in [false, true] {
                    let compiled = regex_compile(pattern, posix, case_fold).expect("compile");
                    for &start in &positions {
                        for &end in positions.iter().filter(|&&end| end >= start) {
                            let ctx = positions.iter().copied().find(|&p| p > end).unwrap_or(text.len());
                            let range = (end - start).cast_signed();
                            assert_eq!(
                                search_snapshot(&compiled, &text.as_bytes()[..ctx], start, range, start),
                                search_snapshot(&compiled, text.as_bytes(), start, range, start),
                                "{pattern:?} in {text:?}, {start}..={end}, fold={case_fold}, posix={posix}"
                            );
                        }
                    }
                }
            }
        }
    }
}

#[test]
fn core_matching_constructs_report_exact_spans_and_groups() {
    let cases = [
        MatchCase("hello", "say hello world", 0, Some(&[(4, 9)])),
        MatchCase("h.llo", "say hello world", 0, Some(&[(4, 9)])),
        MatchCase("h.llo", "h\nllo", 0, None),
        MatchCase("^hello", "hello world", 0, Some(&[(0, 5)])),
        MatchCase("^hello", "say\nhello", 1, Some(&[(4, 9)])),
        MatchCase("^hello", "say hello", 4, None),
        MatchCase("world$", "hello world\nnext", 0, Some(&[(6, 11)])),
        MatchCase("\\(hel\\)lo", "hello", 0, Some(&[(0, 5), (0, 3)])),
        MatchCase("\\bhello\\b", "say hello world", 0, Some(&[(4, 9)])),
        MatchCase("\\bhello\\b", "say helloworld", 0, None),
        MatchCase("hel*o", "heo", 0, Some(&[(0, 3)])),
        MatchCase("hel*o", "hello", 0, Some(&[(0, 5)])),
        MatchCase("hel*o", "hellllo", 0, Some(&[(0, 7)])),
        MatchCase("[abc]", "xbz", 0, Some(&[(1, 2)])),
        MatchCase("[abc]", "xyz", 0, None),
        MatchCase("[0-9]+", "foo 123 bar", 0, Some(&[(4, 7)])),
        MatchCase("\\sw+", "hello world", 0, Some(&[(0, 5)])),
        MatchCase("\\sw+", "hello_world", 0, Some(&[(0, 5)])),
        MatchCase("\\(a\\)\\1", "aa", 0, Some(&[(0, 2), (0, 1)])),
        MatchCase("\\(a\\)\\1", "ab", 0, None),
        MatchCase("\\(ab\\)\\1", "xabab", 0, Some(&[(1, 5), (1, 3)])),
        MatchCase("\\(foo\\|bar\\)", "test bar baz", 0, Some(&[(5, 8), (5, 8)])),
    ];
    for MatchCase(pattern, text, start, groups) in cases {
        let compiled = regex_compile(pattern, false, false).expect("compile");
        let want = groups.map(snapshot_from_groups);
        let range = (text.len() - start).cast_signed();
        let got = search_snapshot(&compiled, text.as_bytes(), start, range, start);
        assert_eq!(got, want, "{pattern:?} in {text:?} from {start}");
    }
}

#[test]
fn test_nongreedy_optional_prefers_zero() {
    // Behavioral law for `P??Q` (no shared captures): try `Q` first; only if
    // `Q` fails at `pos`, backtrack into `PQ`.
    for (body, tail) in [("a", ""), (".", ""), ("a", "b"), ("a", "a"), ("[a-z]", "b")] {
        let lazy = regex_compile(&format!("{body}??{tail}"), false, false).expect("compile");
        let skip = regex_compile(tail, false, false).expect("compile");
        let take = regex_compile(&format!("{body}{tail}"), false, false).expect("compile");
        for text in ["", "a", "aa", "aaa", "ab", "b", "xy", "ba"] {
            for pos in char_positions(text) {
                let bytes = text.as_bytes();
                let expected = match_snapshot(&skip, bytes, pos, bytes.len(), 0)
                    .or_else(|| match_snapshot(&take, bytes, pos, bytes.len(), 0));
                assert_eq!(
                    match_snapshot(&lazy, bytes, pos, bytes.len(), 0),
                    expected,
                    "{body}??{tail} in {text:?} at {pos}"
                );
            }
        }
    }
    assert_eq!(search_span("x*a??", "xxaa"), Some((0, 2)));
    let captured = regex_compile("\\(a??\\)b", false, false).expect("compile");
    assert_eq!(search_snapshot(&captured, b"ab", 0, 2, 0), Some(snapshot_from_groups(&[(0, 2), (0, 1)])));
    assert_eq!(search_snapshot(&captured, b"b", 0, 1, 0), Some(snapshot_from_groups(&[(0, 1), (0, 0)])));
}

#[test]
fn test_word_boundary_at_string_edges() {
    let syn = DefaultSyntaxLookup;
    let is_word = |c: Option<char>| c.is_some_and(|ch| syn.char_syntax(ch) == SyntaxClass::Word);
    let specs: [(&str, BoundaryOracle); 4] = [
        ("\\b", |edge, prev, next| edge || (prev != next)),
        ("\\B", |edge, prev, next| !edge && (prev == next)),
        ("\\<", |_edge, prev, next| next && !prev),
        ("\\>", |_edge, prev, next| prev && !next),
    ];
    for (pattern, oracle) in specs {
        let compiled = regex_compile(pattern, false, false).expect("compile");
            for text in ["", ".", "a", "ab", ".)_aA", "a,b", "é.", "中文 "] {
                let mut first_expected = None;
                for pos in char_positions(text) {
                    let prev = is_word(text[..pos].chars().next_back());
                    let next = is_word(text[pos..].chars().next());
                    let want = oracle(pos == 0 || pos == text.len(), prev, next);
                    first_expected = first_expected.or(want.then_some(pos));
                    let matched = re_match(&compiled, text.as_bytes(), pos, text.len(), &syn, 0).is_some();
                    assert_eq!(matched, want, "{pattern:?} in {text:?} at {pos}");
                }
                let found = re_search(&compiled, text.as_bytes(), 0, text.len().cast_signed(), &syn, 0).map(|(p, _)| p);
                assert_eq!(found, first_expected, "search {pattern:?} in {text:?}");
            }
    }
    assert_eq!(search_span("\\W\\b", ","), Some((0, 1)));
}

#[test]
fn test_explicit_group_number_collision_and_re_nsub() {
    for bad in ["\\(\\(?1:\\)\\)", "\\(\\(\\(?2:\\)\\)\\)", "\\(?0:a\\)", "\\(?1a\\)"] {
        let err = regex_compile(bad, false, false).err().unwrap_or_else(|| panic!("{bad:?} must fail"));
        assert_eq!(err.message, "Invalid regular expression", "{bad:?}");
    }
    // Sequential reuse and non-colliding nesting are legal, and a following
    // auto-numbered group takes `++re_nsub` rather than colliding with group 2.
    let cases = [
        MatchCase("\\(?1:\\)\\(?1:\\)", "", 0, Some(&[(0, 0), (0, 0)])),
        MatchCase("\\(\\)\\(?1:\\)", "", 0, Some(&[(0, 0), (0, 0)])),
        MatchCase("\\(\\(?2:\\)\\)", "", 0, Some(&[(0, 0), (0, 0), (0, 0)])),
        MatchCase("\\(?1:a\\)\\(?1:b\\)", "ab", 0, Some(&[(0, 2), (1, 2)])),
        MatchCase("\\(a\\)\\(?1:b\\)", "ab", 0, Some(&[(0, 2), (1, 2)])),
        MatchCase("\\(a\\(?2:b\\)\\)", "ab", 0, Some(&[(0, 2), (0, 2), (1, 2)])),
        MatchCase("\\(?2:\\(?1:x\\)\\)\\(y\\)", "xy", 0, Some(&[(0, 2), (0, 1), (0, 1), (1, 2)])),
    ];
    for MatchCase(pattern, text, _, groups) in cases {
        let compiled = regex_compile(pattern, false, false).expect("compile");
        assert_eq!(
            search_snapshot(&compiled, text.as_bytes(), 0, text.len().cast_signed(), 0),
            groups.map(snapshot_from_groups),
            "{pattern:?} on {text:?}"
        );
    }
}

#[test]
fn default_syntax_lookup_uses_gnu_standard_classes() {
    let syn = DefaultSyntaxLookup;
    for (ch, expected) in [
        ('a', SyntaxClass::Word),
        ('$', SyntaxClass::Word),
        ('\u{4e2d}', SyntaxClass::Word),
        ('_', SyntaxClass::Symbol),
        ('-', SyntaxClass::Symbol),
        (' ', SyntaxClass::Whitespace),
        ('\t', SyntaxClass::Whitespace),
        ('\n', SyntaxClass::Whitespace),
        ('\r', SyntaxClass::Whitespace),
        ('\u{0c}', SyntaxClass::Whitespace),
    ] {
        assert_eq!(syn.char_syntax(ch), expected, "{ch:?}");
    }
}

#[test]
fn test_compile_errors_report_gnu_messages() {
    for (pattern, expected) in [
        ("\\([^ \t\n]+ \\1\\)", "Invalid back reference"),
        ("\\(a\\)\\2", "Invalid back reference"),
        ("[invalid", "Unmatched [ or [^"),
        ("[^", "Unmatched [ or [^"),
        ("[a-", "Premature end of regular expression"),
        ("[[:bogus:]]", "Invalid character class name"),
        ("a\\", "Trailing backslash"),
        ("\\)", "Unmatched ) or \\)"),
        ("\\(a", "Unmatched ( or \\("),
        ("\\(?", "Unmatched ( or \\("),
        ("\\(?1", "Premature end of regular expression"),
        ("\\c", "Premature end of regular expression"),
        ("\\C", "Premature end of regular expression"),
    ] {
        let err = regex_compile(pattern, false, false).err().unwrap_or_else(|| panic!("{pattern:?} must fail"));
        assert_eq!(err.message, expected, "{pattern:?}");
    }
}

/// Folding case, a class asks the syntax table about the folded character,
/// and `\w` about the one in the text.
#[test]
fn classes_read_the_syntax_of_the_folded_character() {
    struct Accents;
    impl SyntaxLookup for Accents {
        fn char_syntax(&self, c: char) -> SyntaxClass {
            if c == 'é' { SyntaxClass::Punctuation } else { crate::standard_syntax_class_for_char(c) }
        }
        fn char_has_category(&self, _: char, _: u8) -> bool { false }
        fn position_dependent(&self) -> bool { false }
    }
    for (source, fold, upper) in [("[[:punct:]]", false, false), ("[[:punct:]]", true, true), ("[[:word:]]", false, true), ("[[:word:]]", true, false), ("\\w", true, true)] {
        let pattern = regex_compile(source, false, fold).expect("compiles");
        assert_eq!(re_match(&pattern, "É".as_bytes(), 0, 2, &Accents, 0).is_some(), upper, "{source} {fold}");
    }
}

/// A syntax class or a category is named by a character, whatever its length.
/// None beyond ASCII names one. GNU's `W` names what `w` does.
#[test]
fn a_designator_is_a_whole_character() {
    let word = regex_compile("\\sW", false, false).expect("compiles");
    assert_eq!(re_search(&word, b" xy", 0, 3, &DefaultSyntaxLookup, 0).map(|(at, _)| at), Some(1));
    for (source, expected) in [("\\Sé$", Some(1)), ("\\Cé$", Some(1)), ("\\cé", None), ("\\Cλ\\C]", Some(0)), ("\\C\u{80}\\'", Some(1))] {
        let pattern = regex_compile(source, false, false).expect("compiles");
        let found = re_search(&pattern, b"xy", 0, 2, &DefaultSyntaxLookup, 0).map(|(at, _)| at);
        assert_eq!(found, expected, "{source}");
    }
}

#[test]
fn test_multibyte_charset_matches_character_predicate_oracle() {
    let alphabet = [
        'a', 'b', 'z', 'à', 'á', 'â', 'è', 'é', 'ö', 'ü', 'ý', '你', '好', '世', '中', '😀',
    ];
    let specs: [(&str, CharPredicate); 6] = [
        ("[àáâ]", |c| matches!(c, 'à' | 'á' | 'â')),
        ("[é-ü]", |c| ('é'..='ü').contains(&c)),
        ("[^à]", |c| c != 'à'),
        ("[^é-ü]", |c| !('é'..='ü').contains(&c)),
        ("[aéz]", |c| matches!(c, 'a' | 'é' | 'z')),
        ("[你好世]", |c| matches!(c, '你' | '好' | '世')),
    ];
    for (pattern, pred) in specs {
        let compiled = regex_compile(pattern, false, false).expect("compile");
        for ch in alphabet {
            let mut buf = [0u8; 4];
            let s = ch.encode_utf8(&mut buf);
            let got = re_match(&compiled, s.as_bytes(), 0, s.len(), &DefaultSyntaxLookup, 0).map(|(e, _)| e);
            assert_eq!(got, pred(ch).then_some(s.len()), "{pattern:?} on {ch:?}");
        }
    }
    assert_eq!(search_span("[àáâ]", "hello á world"), Some((6, 8)));
    assert_eq!(search_span("[àáâ]", "hello world"), None);
    assert_eq!(search_span("[é-ü]", "hello ö world"), Some((6, 8)));
    assert_eq!(search_span("[aéz]", "hello z world"), Some((6, 7)));
    assert_eq!(search_span("[你好世]", "say 好 to the world"), Some((4, 7)));
}

/// A bracket's characters beyond Unicode are their own codes, as GNU's range
/// table holds them: none stands in for another, nor for U+FFFD.
#[test]
fn test_multibyte_charset_beyond_unicode_matches_only_its_own_codes() {
    assert_eq!(search_emacs_multibyte(b"[\xf4\x90\x80\x80]", b"a\xf4\x9f\x98\x80b\xf4\x90\x80\x80"), Some(6));
    assert_eq!(search_emacs_multibyte(b"[\xef\xbf\xb8-\xf0\x90\x80\x88]", b"a\xf4\x90\x80\x80b\xef\xbf\xbd"), Some(6));
    assert_eq!(search_emacs_multibyte(b"[[:nonascii:]]", b"a\xf4\x90\x80\x80"), Some(1));
}

/// GNU's ISPRINT and ISGRAPH read the code: a lone surrogate, a code beyond
/// Unicode and a raw byte have no category, so are neither, where U+FFFD is
/// both.
#[test]
fn test_print_and_graph_refuse_codes_without_a_category() {
    for code in [&b"\xed\xa0\x80"[..], b"\xf4\x90\x80\x80", b"\xc1\xa9"] {
        let before = [code, b"\xef\xbf\xbd"].concat();
        let after = [&b"\xef\xbf\xbd"[..], code].concat();
        for class in [&b"[[:print:]]"[..], b"[[:graph:]]"] {
            assert_eq!(search_emacs_multibyte(class, &before), Some(code.len()), "{class:?} {code:?}");
        }
        for class in [&b"[^[:print:]]"[..], b"[^[:graph:]]"] {
            assert_eq!(search_emacs_multibyte(class, &after), Some(3), "{class:?} {code:?}");
        }
    }
}

/// Brackets of every kind under every operator.
#[test]
fn test_brackets_under_operators() {
    let cases = [
        SpanCase("[é]\\|x", "é", Some((0, 2))),
        SpanCase("[ç-ï]\\|x", "é", Some((0, 2))),
        SpanCase("[ç-ï]\\|x", "z", None),
        SpanCase("[ç-ï]*x", "ééx", Some((0, 5))),
        SpanCase("[ç-ï]+x", "ééx", Some((0, 5))),
        SpanCase("[ç-ï]+x", "x", None),
        SpanCase("[ç-ï]?x", "éx", Some((0, 3))),
        SpanCase("[ç-ï]*?x", "ééx", Some((0, 5))),
        SpanCase("[ç-ï]+?x", "ééx", Some((0, 5))),
        SpanCase("[ç-ï]??x", "éx", Some((0, 3))),
        SpanCase("[ç-ï]\\{2\\}x", "ééx", Some((0, 5))),
        SpanCase("[ç-ï]\\{0\\}x", "éx", Some((2, 3))),
        SpanCase("[[:alpha:]]\\|0", "é", Some((0, 2))),
        SpanCase("[[:alpha:]]+0", "éé0", Some((0, 5))),
        SpanCase("[[:alpha:]]??0", "é0", Some((0, 3))),
        SpanCase("[a-c]\\|x", "b", Some((0, 1))),
        SpanCase("[a-c]\\|x", "x", Some((0, 1))),
        SpanCase("[a-c]\\|x", "z", None),
        SpanCase("[a-c]*[ç-ï]", "abcé", Some((0, 5))),
    ];
    for SpanCase(pattern, text, expected) in cases {
        assert_eq!(search_span(pattern, text), expected, "{pattern:?} on {text:?}");
    }
    let grouped = regex_compile("\\([ç-ï]\\)\\|z", false, false).expect("compile");
    assert_eq!(search_snapshot(&grouped, "é".as_bytes(), 0, 2, 0), Some(snapshot_from_groups(&[(0, 2), (0, 2)])));
}

#[test]
fn test_stacked_quantifiers_fold_like_gnu() {
    let pairs = [
        ("a**", "a*"), ("a*+", "a*"), ("a+*", "a*"), ("a?*", "a*"), ("a?+", "a*"),
        ("a++", "a+"), ("a*?*", "a*?"), ("a+?+", "a+?"), ("a???", "a??"),
        ("a*?*b", "a*?b"), ("a???b", "a??b"), ("a++b", "a+b"),
    ];
    let texts = ["", "b", "a", "ab", "aaa", "aaab", "bbb", "baaa"];
    for (stacked, canonical) in pairs {
        let got_pat = regex_compile(stacked, false, false).expect("compile stacked");
        let want_pat = regex_compile(canonical, false, false).expect("compile canonical");
        for text in texts {
            let bytes = text.as_bytes();
            let range = bytes.len().cast_signed();
            assert_eq!(
                search_snapshot(&got_pat, bytes, 0, range, 0),
                search_snapshot(&want_pat, bytes, 0, range, 0),
                "search {stacked:?} vs {canonical:?} on {text:?}"
            );
            for pos in 0..=bytes.len() {
                assert_eq!(
                    match_snapshot(&got_pat, bytes, pos, bytes.len(), 0),
                    match_snapshot(&want_pat, bytes, pos, bytes.len(), 0),
                    "match {stacked:?} vs {canonical:?} on {text:?} at {pos}"
                );
            }
        }
    }
}

#[test]
fn cntrl_class_excludes_del_like_gnu() {
    // Test both unfolded (compile-time bitmap) and folded (runtime class predicate)
    // paths so DEL (0x7F) is excluded in both; mirrors json.el's `(rx (in ?\" ?\\ cntrl))`.
    for case_fold in [false, true] {
        let cntrl = regex_compile("[[:cntrl:]]", false, case_fold).expect("compile");
        let json_escape = regex_compile("[\"\\\\[:cntrl:]]", false, case_fold).expect("compile");
        for byte in 0u8..128 {
            let input = [byte];
            assert_eq!(
                re_match(&cntrl, &input, 0, 1, &DefaultSyntaxLookup, 0).is_some(),
                byte < 0x20,
                "[[:cntrl:]] fold={case_fold} byte {byte:#04x}"
            );
            assert_eq!(
                re_match(&json_escape, &input, 0, 1, &DefaultSyntaxLookup, 0).is_some(),
                byte < 0x20 || byte == b'"' || byte == b'\\',
                "json cntrl fold={case_fold} byte {byte:#04x}"
            );
        }
    }
}

#[test]
fn posix_space_class_matches_newline_cr_under_standard_syntax() {
    let syn = DefaultSyntaxLookup;
    let space = regex_compile("[[:space:]]", false, false).expect("compile");
    for byte in 0u8..128 {
        let expected = syn.char_syntax(char::from(byte)) == SyntaxClass::Whitespace;
        assert_eq!(re_match(&space, &[byte], 0, 1, &syn, 0).is_some(), expected, "[[:space:]] byte {byte:#04x}");
    }
    for byte in [b'\n', b'\r', b' ', b'\t', 0x0c] {
        assert!(re_match(&space, &[byte], 0, 1, &syn, 0).is_some(), "[[:space:]] must match {byte:#04x}");
    }
}

/// An assertion at the search's end reads the character after it, but a
/// word or symbol start does not hold there.
#[test]
fn a_backward_match_asserts_at_its_end_like_gnu() {
    for (pattern, start, end) in [(" \\<", 3, 4), (" \\_<", 3, 4), (" \\b", 7, 8)] {
        let compiled = regex_compile(pattern, false, false).expect("compile");
        let found = re_search(&compiled, b"one two three", 8, -8, &DefaultSyntaxLookup, 8);
        assert_eq!(found.map(|(at, regs)| (at, regs.end[0])), Some((start, end)), "{pattern:?}");
    }
}

#[test]
fn bounded_bol_search_agrees_with_exhaustive_candidates() {
    for text in ["", "aa\nz", "a\n\nz\n", "é中\n日\nz\nZ"] {
        let positions = char_positions(text);
        for pattern in ["^", "^z", "^\\(\\)", "^\\(z\\)", "^z?", "^$", "^日"] {
            for case_fold in [false, true] {
                let compiled = regex_compile(pattern, false, case_fold).expect("compile");
                for &start in &positions {
                    for &end in positions.iter().filter(|&&end| end >= start) {
                        let expected = positions
                            .iter()
                            .copied()
                            .filter(|&pos| pos >= start && pos <= end)
                            .find_map(|pos| {
                                match_snapshot(&compiled, text.as_bytes(), pos, end, start)
                                    .map(|(_, s, e)| (pos, s, e))
                            });
                        let actual = search_snapshot(&compiled, text.as_bytes(), start, (end - start).cast_signed(), start);
                        assert_eq!(actual, expected, "{pattern:?} in {text:?}, {start}..={end}, fold={case_fold}");
                    }
                }
            }
        }
    }
}
