//! The syntax-aware first-character set: a pattern that can start with
//! `\sC` enters the matcher only at characters of that class, where the
//! table alone gives the classes.

use crate::engine::pattern::{MatchRegisters, regex_compile};
use crate::engine::facts::{Run, Tables};
use crate::standard::Standard;
use crate::test_utils::{attempts, every_start, find_within, re_match, re_search};
use crate::syntax_class::SyntaxClass;

fn lead_of(pattern: &str, fold: bool) -> Option<(Vec<u8>, u16)> {
    let compiled = regex_compile(pattern, false, fold).expect("pattern compiles");
    compiled.program.lead.map(|lead| ((0..128u8).filter(|&byte| lead.bytes >> byte & 1 != 0).collect(), lead.classes))
}

#[test]
fn syntax_leads() {
    let class = |c: SyntaxClass| 1u16 << (c as u16);
    for (pattern, expected) in [
        ("\\s|", Some((vec![], class(SyntaxClass::StringFence)))),
        ("[;:,]\\|\\(=\\|\\s(\\)", Some((b",:;=".to_vec(), class(SyntaxClass::Open)))),
        ("\\_<\\sw+x", Some((vec![], class(SyntaxClass::Word)))),
        ("\\=\\s-*#", Some((b"#".to_vec(), class(SyntaxClass::Whitespace)))),
        ("\\S-a", Some((vec![], !class(SyntaxClass::Whitespace)))),
        ("\\(?:\\sw\\|\\s_\\)+:", Some((vec![], class(SyntaxClass::Word) | class(SyntaxClass::Symbol)))),
        ("\\sw\\|[[:space:]]", Some((vec![], class(SyntaxClass::Word) | class(SyntaxClass::Whitespace)))),
        ("\\sw\\|[[:digit:]]", Some((b"0123456789".to_vec(), class(SyntaxClass::Word)))),
        // No class leads, a nullable start, or anything can lead.
        ("abc", None),
        ("\\sw*", None),
        ("\\sw\\|\\S-\\|\\s-", None),
        ("\\sw\\|\\cg", None),
        ("\\(\\sw\\)?\\1", None),
    ] {
        assert_eq!(lead_of(pattern, false), expected, "{pattern:?}");
    }
    assert_eq!(lead_of("\\s|\\|a", true), Some((b"Aa".to_vec(), class(SyntaxClass::StringFence))));
}

/// The standard table with `syntax-table` properties at some positions, each
/// a table of one class.
struct Propertized {
    properties: Vec<Option<SyntaxClass>>,
}
impl Propertized {
    fn property(&self, at: usize) -> Option<SyntaxClass> {
        self.properties.get(at).copied().flatten()
    }
}
impl Tables for Propertized {
    fn class(&self, table: u64, code: u32) -> SyntaxClass {
        if table == 0 { return Standard.class(0, code); }
        self.property(usize::try_from(table).expect("a position") - 1).expect("a property")
    }
    fn member(&self, set: u8, code: u32) -> bool {
        Standard.member(set, code)
    }
    fn varies(&self) -> bool {
        true
    }
    /// A property's own value names it, from where it begins.
    fn run(&self, at: usize) -> Run {
        let (own, len) = (self.property(at), self.properties.len());
        let start = (0..at.min(len)).rev().find(|&at| self.property(at) != own).map_or(0, |at| at + 1);
        let end = (at..len).find(|&at| self.property(at) != own).unwrap_or(if own.is_none() { usize::MAX } else { len });
        Run { table: own.map_or(0, |_| start as u64 + 1), start, end }
    }
}

type Found = Option<(usize, MatchRegisters)>;
fn norm(found: &Found) -> Option<(usize, Vec<i64>, Vec<i64>)> {
    found.as_ref().map(|(at, regs)| (*at, regs.start.to_vec(), regs.end.to_vec()))
}

/// A search for a string fence over text without one tries only where a
/// property could make one.
#[test]
fn a_syntax_led_search_tries_its_classes_only() {
    let text = "a comment of words, (some) punctuation; and no fence at all\n".repeat(100);
    let text = text.as_bytes();
    let size = text.len().cast_signed();
    let compiled = regex_compile("\\s|", false, false).unwrap();
    let (found, tried) = attempts(|| re_search(&compiled, text, 0, size, &Standard, 0));
    assert!(found.is_none());
    assert!(tried <= 1, "{tried} starts tried with no candidate");

    // Three propertied positions, one of them a fence: each is tried.
    let mut properties = vec![None; text.len()];
    properties[100] = Some(SyntaxClass::Word);
    properties[2000] = Some(SyntaxClass::StringFence);
    properties[3000] = Some(SyntaxClass::Punctuation);
    let syntax = Propertized { properties };
    let (found, tried) = attempts(|| re_search(&compiled, text, 0, size, &syntax, 0));
    assert_eq!(found.map(|(at, _)| at), Some(2000));
    assert!(tried <= 2, "{tried} starts tried for two propertied positions");
}

/// Random syntax-led patterns over texts with multibyte characters,
/// properties and a propertize frontier, at every start and bound: the scan
/// equals the exhaustive oracle.
#[test]
fn syntax_lead_fuzz_agrees_with_the_exhaustive_oracle() {
    let mut seed = 0x51a7_1ead_u64;
    let mut next = move |n: usize| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        usize::try_from(seed % n as u64).unwrap()
    };
    let leads = ["\\sw", "\\s-", "\\s(", "\\s|", "\\S-", "\\s.", "a", "[;(]", "\\=\\sw", "\\_<\\s_", "^\\s-", "\\(?:\\sw\\|\\s_\\)", "\u{e9}"];
    let rests = ["", "a", "+", "*;", "\\s-*#", "\\=", "\\(b\\|\u{3b1}\\)?"];
    let alphabet: Vec<&str> = vec!["a", "b", ";", "\n", "(", " ", "#", "_", "\u{e9}", "\u{3b1}"];
    let classes = [SyntaxClass::Word, SyntaxClass::Whitespace, SyntaxClass::StringFence, SyntaxClass::Open, SyntaxClass::Punctuation];
    let mut scanned = 0;
    for _ in 0..500 {
        let arms = 1 + next(3);
        let mut pattern = String::new();
        for arm in 0..arms {
            if arm > 0 {
                pattern.push_str("\\|");
            }
            pattern.push_str(leads[next(leads.len())]);
        }
        let pattern = format!("\\(?:{pattern}\\){}", rests[next(rests.len())]);
        let Ok(compiled) = regex_compile(&pattern, false, false) else { continue };
        if compiled.program.lead.is_some() {
            scanned += 1;
        }
        let text: String = (0..next(24)).map(|_| alphabet[next(alphabet.len())]).collect();
        let text = text.as_bytes();
        let properties = (0..text.len()).map(|_| (next(6) == 0).then(|| classes[next(classes.len())])).collect();
        let syntax = Propertized { properties };
        let starts: Vec<usize> = (0..=text.len()).filter(|&at| at == text.len() || (text[at] & 0xC0) != 0x80).collect();
        for &start in &starts {
            for &stop in &starts {
                let point = starts[next(starts.len())];
                let range = stop.cast_signed() - start.cast_signed();
                let got = re_search(&compiled, text, start, range, &syntax, point);
                let want = every_start(|| re_search(&compiled, text, start, range, &syntax, point));
                assert_eq!(norm(&got), norm(&want), "{pattern:?} in {:?} from {start} to {stop}, point {point}",
                    String::from_utf8_lossy(text));
            }
        }
    }
    assert!(scanned > 150, "the generator must produce syntax-led patterns: {scanned}");
}

/// With case folded, a bracket class holds a letter if either case has the
/// syntax, and `\s-` only what has it: GNU's answers. The filter by syntax
/// passes over none of them.
#[test]
fn a_folded_class_holds_both_cases_of_a_letter() {
    struct One(char);
    impl Tables for One {
        fn class(&self, _: u64, code: u32) -> SyntaxClass {
            if code == u32::from(self.0) { SyntaxClass::Whitespace } else { Standard.class(0, code) }
        }
        fn member(&self, set: u8, code: u32) -> bool {
            Standard.member(set, code)
        }
    }
    for (changed, text, own) in [('a', "A", false), ('a', "a", true), ('A', "a", false), ('A', "A", true)] {
        for (source, matches) in [("[[:space:]]", true), ("[^[:space:]]", false), (r"\s-", own), (r"\S-", !own), (r"\s-\|[[:space:]]", true)] {
            let pattern = regex_compile(source, false, true).expect("compiles");
            let syntax = One(changed);
            let found = [
                re_search(&pattern, text.as_bytes(), 0, 1, &syntax, 0).is_some(),
                find_within(&pattern, text.as_bytes(), 1, -1, (1, false), &syntax, 0).expect("an answer").is_some(),
                re_match(&pattern, text.as_bytes(), 0, 1, &syntax, 0).is_some(),
            ];
            assert_eq!(found, [matches; 3], "{source} on {text}, {changed} is whitespace");
        }
    }
}
