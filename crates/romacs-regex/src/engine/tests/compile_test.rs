//! The limits a pattern compiles under, and positions out of range.

use crate::engine::pattern::{regex_compile, regex_compile_lisp};
use crate::standard::Standard;
use crate::test_utils::{re_match, re_search};

fn too_big(source: &str) -> bool {
    match regex_compile(source, false) {
        Ok(_) => false,
        Err(error) => {
            assert_eq!(error.message, "Regular expression too big");
            true
        }
    }
}

/// The limit is on instructions. A literal is one, however long: Lisp's
/// `search-forward` compiles its string.
#[test]
fn a_program_past_the_limit_is_too_big() {
    let long = "x".repeat(1 << 20);
    for source in [long.clone(), format!(r"\(?:{long}\)*"), format!(r"{long}\|y"), r"\(?2147483647:x\)".to_owned(), ".".repeat(32_766)] {
        assert!(!too_big(&source), "{} bytes", source.len());
    }
    for source in [".".repeat(32_767), "a?".repeat(1 << 16), r"\(?:a\|".repeat(20_000), r"\(?2147483648:x\)".to_owned()] {
        assert!(too_big(&source), "{} bytes", source.len());
    }
}

/// Each level of a nest hands its characters to the next.
#[test]
fn nested_alternatives_make_one_flat_class() {
    let depth = 5000;
    let source = format!(r"{}b{}", r"\(?:a\|".repeat(depth), r"\)".repeat(depth));
    let pattern = regex_compile(&source, false).expect("compiles");
    assert_eq!(pattern.program.classes.len(), 1);
    assert_eq!(re_search(&pattern, b"xb", 0, 2, &Standard, 0).map(|(at, _)| at), Some(1));
}

/// Loops around loops leave the states and the first bytes in bounds.
#[test]
fn states_are_bounded() {
    let optional = format!(r"\(?:a*\)*z\(?:{}\)\{{4095\}}", "b?".repeat(2048));
    let nest = format!("{}a{}", r"\(?:".repeat(8000), r"*b\)*".repeat(8000));
    for source in [optional, nest] {
        let program = regex_compile(&source, false).expect("compiles").program;
        assert!(program.states <= 1 << 14, "{}", program.states);
    }
}

#[test]
fn group_numbers_above_gnus_max_regnum_never_alias_lower_slots() {
    for source in [
        r"\(a\)\(?255:b\)\(c\)\(d\)",
        r"\(a\)\(?255:b\)\(?256:c\)\(?257:d\)",
    ] {
        let pattern = regex_compile(source, false).expect("high group numbers are legal");
        assert_eq!(pattern.program.groups, 257);
        let (end, regs) =
            re_match(&pattern, b"abcd", 0, 4, &Standard, 0).expect("match");
        assert_eq!(end, 4);
        assert_eq!((regs.start[0], regs.end[0]), (0, 4));
        assert_eq!((regs.start[1], regs.end[1]), (0, 1));
        assert_eq!((regs.start[255], regs.end[255]), (1, 2));
        assert_eq!(regs.start.len(), 256, "later groups take no room");
    }
}

#[test]
fn backward_search_accepts_the_full_signed_range() {
    let pattern = regex_compile("a", false).expect("literal");
    let found = re_search(&pattern, b"abc", 3, isize::MIN, &Standard, 0);
    assert_eq!(found.map(|(at, _)| at), Some(0));
}

#[test]
fn out_of_bounds_starts_cannot_become_match_registers() {
    let pattern = regex_compile("", false).expect("empty");
    for start in [4, usize::MAX] {
        assert!(re_match(&pattern, b"abc", start, start, &Standard, 0).is_none());
        assert!(re_search(&pattern, b"abc", start, -1, &Standard, 0).is_none());
    }
}

#[test]
fn backreference_cannot_read_beyond_the_physical_input() {
    let pattern = regex_compile(r"\(a\)\1", false).expect("backreference");
    assert!(re_match(&pattern, b"a", 0, usize::MAX, &Standard, 0).is_none());
}

/// A letter and a raw byte are as many bytes as a longer letter and the start
/// of another, which reads as that raw byte.
#[test]
fn a_backreference_does_not_end_inside_a_character() {
    let source = [r"\(в".as_bytes(), b"\xC1\xA1", br"\)\1"].concat();
    let pattern = regex_compile_lisp(&crate::EmacsStr::multibyte(&source), true).expect("backreference");
    let end = |rest: &[u8]| {
        let text = [&source[2..6], rest].concat();
        re_search(&pattern, &text, 0, text.len().cast_signed(), &Standard, 0).map(|(at, regs)| (at, regs.end[0]))
    };
    assert_eq!(end("\u{1c80}\u{1c80}".as_bytes()), None);
    assert_eq!(end(&["В".as_bytes(), b"\xC1\xA1"].concat()), Some((0, 8)));
}

/// However its members come, a set keeps them in order and apart, so that
/// a test of one character is short and the compiler's work is linear.
#[test]
fn a_set_keeps_its_ranges_merged() {
    let ranges = |source: &str, fold| {
        let pattern = regex_compile(source, fold).expect("compiles");
        pattern.program.classes[0].ranges().to_vec()
    };
    assert_eq!(ranges(&format!("[{}]", "É".repeat(80_000)), true), [(0xc9, 0xc9), (0xe9, 0xe9)]);
    assert_eq!(ranges("[λé-ëηê-íθ]", false), [(0xe9, 0xed), (0x3b7, 0x3b8), (0x3bb, 0x3bb)]);
    // Every other character, the last first, past the first merge.
    let apart: Vec<_> = (0..4000u32).map(|n| 0x4e00 + 2 * n).collect();
    let source: String = apart.iter().rev().filter_map(|&c| char::from_u32(c)).collect();
    assert_eq!(ranges(&format!("[{source}]"), false), apart.iter().map(|&c| (c, c)).collect::<Vec<_>>());
}
