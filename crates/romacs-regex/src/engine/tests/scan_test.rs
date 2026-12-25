//! What a search passes over holds no match: every scan against the search
//! that runs the program from every start.

use crate::emacs_char;
use crate::engine::pattern::regex_compile;
use crate::engine::search::STARTS;
use crate::standard::Standard;
use crate::engine::translate::CaseTranslation;
use crate::test_utils::{attempts, every_start, find, re_search};

/// The first-byte sets of folded patterns rest on this: the standard
/// translation keeps ASCII in ASCII and all else out of it.
#[test]
fn standard_translation_keeps_non_ascii_out_of_ascii() {
    let table = CaseTranslation::standard();
    for c in 0..=emacs_char::MAX_CHAR {
        assert_eq!(c < 0x80, table.translate(c) < 0x80, "{c:#x} -> {:#x}", table.translate(c));
    }
}

/// Patterns covering every shape of scan.
const PATTERNS: &[&str] = &[
    "(defun",
    "defun",
    "(defun \\([-a-z0-9]+\\)",
    "k",
    "s",
    "i",
    "K",
    "[a-c]x",
    "[k-m]",
    "[^a]",
    "\\_<let\\*?\\_>",
    "\\(catch\\|throw\\)",
    "x*y",
    "\\bfoo",
    "é",
    "\\(?:x\\|é\\)",
    "ß",
    "σ",
    "Ａ",
    ".",
    "^k",
    "",
    "a\\|",
    "\u{0}",
    "жq",
    "Жq\\|σq",
    "\\(Жq\\)",
    "\\(def\\|let\\)[a-z]*",
    "\\(a\\|b\\|c\\)$",
    "[ab]\\{1,2\\}",
    "\u{7f}",
];

/// Multibyte texts: every character whose Unicode case partner is ASCII (K,
/// İ, ı, ſ), other case pairs, CJK, raw eight-bit characters (C0/C1 forms),
/// and malformed (non-overlong) sequences.
const MULTIBYTE: &[&[u8]] = &[
    b"",
    "xK(DEFUN a)(defun b)k Kk".as_bytes(),
    "İıſ Iis ß ẞ SS Σσς Ａａ 中文 k\nK ſ".as_bytes(),
    "\n(deſun x)\n(Defun LET* let)".as_bytes(),
    b"a\xC1\xBFk\xC0\x80K \xC3\xA9\xC3\x89x",
    "ЖЖqжQ xΣqςQ\néЖq😀жq (let abca\u{7f}b".as_bytes(),
    b"\xE3(Defun\xE3\x80(defun)\xE3\x80\x28\x00k",
];

/// Unibyte texts: one character per byte, Latin-1 case pairs among them.
const UNIBYTE: &[&[u8]] = &[
    b"",
    b"x\xC9y\xE9 (DEFUN a) k K \xDF\xFF\xB5\xD7",
    b"\n(defun \xC9)\x00(Defun b) \xE9\xC3\xA9 let*",
];

/// Every start and limit, those inside a character too, as a host's byte
/// bounds might be.
#[test]
fn a_scan_agrees_with_every_start() {
    for (multibyte, texts) in [(true, MULTIBYTE), (false, UNIBYTE)] {
        for source in PATTERNS {
            for fold in [false, true] {
                let mut pattern = regex_compile(source, fold).expect("compiles");
                pattern.set_target_multibyte(multibyte);
                for &text in texts {
                    for start in 0..=text.len() {
                        for limit in 0..=text.len() {
                            let range = limit.cast_signed() - start.cast_signed();
                            let search = || re_search(&pattern, text, start, range, &Standard, start);
                            assert_eq!(search(), every_start(search), "{source:?} fold={fold} multibyte={multibyte} {text:x?} {start} -> {limit}");
                        }
                    }
                }
            }
        }
    }
}

/// A host may start a search inside a character: the match begins at the
/// next one.
#[test]
fn a_search_from_inside_a_character_starts_at_the_next_one() {
    let pattern = regex_compile(".", false).expect("compiles");
    let (at, regs) = re_search(&pattern, "éa".as_bytes(), 1, 2, &Standard, 0).expect("`.` matches the `a`");
    assert_eq!((at, regs.start[0], regs.end[0]), (2, 2, 3));
}

/// The same past the span from which a search looks for literals.
#[test]
fn a_long_scan_agrees_with_every_start() {
    // Words written with either small letter of a capital.
    let greek = format!("ΟΔΟΣ ϐάρος {}Οδοσ µέτρο οδος ΒΆΡΟΣ ", "λόγος ".repeat(60));
    compare_long(greek.as_bytes(), &["οδος", "οδοσ", "ΟΔΟΣ", "βάρο[ς]", "ϐάρ\\(ο\\)", "\\(?:μέ\\|ϐά\\)", "[ϐ-ϕ]άρ", "[Α-Ω]δο", "ς ο", "\\_<οδο"]);
    let mut text = "(defmacro one) é(defun two) LET* ".as_bytes().to_vec();
    text.extend(std::iter::repeat_n(b'x', 300));
    text.extend_from_slice("ä(defmacro three)(def let*".as_bytes());
    let sources = [
        "defmacro", "(def\\(un\\|macro\\)", "[(x]def", "o\\'", "é(def", "mac\\(ro\\)", "ä(defmacro three)", "\\(let\\|def\\)",
        "\\_<let", "d+ef", "\\(?:de\\)\\{1,2\\}f", "^(\\|def",
    ];
    compare_long(&text, &sources);
}

fn compare_long(text: &[u8], sources: &[&str]) {
    for source in sources {
        for fold in [false, true] {
            let pattern = regex_compile(source, fold).expect("compiles");
            for start in [text.len(), text.len() - 3, 340, 40, 20, 5, 0] {
                for limit in [0, 3, 16, 300, text.len()] {
                    let range = limit.cast_signed() - start.cast_signed();
                    let search = || re_search(&pattern, text, start, range, &Standard, start);
                    assert_eq!(search(), every_start(search), "{source:?} fold={fold} {start} -> {limit}");
                }
            }
        }
    }
}

/// A stretch ends inside a literal, and a shorter one follows its start.
#[test]
fn a_stretch_cuts_no_literal() {
    let pattern = regex_compile(r"xbcdefgh\|cde", false).expect("compiles");
    for at in [STARTS - 3, STARTS, STARTS + 1, STARTS + 2] {
        let text = format!("{}xbcdefgh{}", "z".repeat(at), "z".repeat(100));
        for more in [false, true] {
            let found = find(&pattern, text.as_bytes(), 0, text.len().cast_signed(), &Standard, 0, more);
            assert_eq!(found.map(|found| found.map(|(start, _)| start)), Ok(Some(at)), "more={more}");
        }
    }
}

/// Each scan tries what it says and no more.
#[test]
fn a_scan_tries_only_its_candidates() {
    let text = format!("{}(throw x)", "(cat (thr ".repeat(40));
    let tries = |source: &str, fold: bool| {
        let pattern = regex_compile(source, fold).expect("compiles");
        attempts(|| re_search(&pattern, text.as_bytes(), 0, text.len().cast_signed(), &Standard, 0).map(|(at, _)| at))
    };
    // One literal of several; then the first byte alone, folded or not.
    assert_eq!(tries("(\\(catch\\|throw\\)", false), (Some(400), 1));
    assert_eq!(tries("(\\(catch\\|throw\\)", true), (Some(400), 81));
    assert_eq!(tries("(.hrow", false), (Some(400), 81));
    assert_eq!(tries("[(q-z]hrow", false).0, Some(401));
}
