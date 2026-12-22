//! The limits a pattern compiles under, and positions out of range.

use crate::engine::pattern::regex_compile;
use crate::engine::search::{re_match, re_search};
use crate::engine::syntax::DefaultSyntaxLookup;

fn too_big(source: &str) -> bool {
    match regex_compile(source, false, false) {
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
    let pattern = regex_compile(&source, false, false).expect("compiles");
    assert_eq!(pattern.program.classes.len(), 1);
    assert_eq!(re_search(&pattern, b"xb", 0, 2, &DefaultSyntaxLookup, 0).map(|(at, _)| at), Some(1));
}

/// Loops around loops leave the states and the first bytes in bounds.
#[test]
fn states_are_bounded() {
    let optional = format!(r"\(?:a*\)*z\(?:{}\)\{{4095\}}", "b?".repeat(2048));
    let nest = format!("{}a{}", r"\(?:".repeat(8000), r"*b\)*".repeat(8000));
    for source in [optional, nest] {
        let program = regex_compile(&source, false, false).expect("compiles").program;
        assert!(program.states <= 1 << 17, "{}", program.states);
    }
}

#[test]
fn group_numbers_above_gnus_max_regnum_never_alias_lower_slots() {
    for source in [
        r"\(a\)\(?255:b\)\(c\)\(d\)",
        r"\(a\)\(?255:b\)\(?256:c\)\(?257:d\)",
    ] {
        let pattern = regex_compile(source, false, false).expect("high group numbers are legal");
        assert_eq!(pattern.program.groups, 257);
        let (end, regs) =
            re_match(&pattern, b"abcd", 0, 4, &DefaultSyntaxLookup, 0).expect("match");
        assert_eq!(end, 4);
        assert_eq!((regs.start[0], regs.end[0]), (0, 4));
        assert_eq!((regs.start[1], regs.end[1]), (0, 1));
        assert_eq!((regs.start[255], regs.end[255]), (1, 2));
        assert_eq!(regs.num_regs(), 256, "later groups take no room");
    }
}

#[test]
fn backward_search_accepts_the_full_signed_range() {
    let pattern = regex_compile("a", false, false).expect("literal");
    let found = re_search(&pattern, b"abc", 3, isize::MIN, &DefaultSyntaxLookup, 0);
    assert_eq!(found.map(|(at, _)| at), Some(0));
}

#[test]
fn out_of_bounds_starts_cannot_become_match_registers() {
    let pattern = regex_compile("", false, false).expect("empty");
    for start in [4, usize::MAX] {
        assert!(re_match(&pattern, b"abc", start, start, &DefaultSyntaxLookup, 0).is_none());
        assert!(re_search(&pattern, b"abc", start, -1, &DefaultSyntaxLookup, 0).is_none());
    }
}

#[test]
fn backreference_cannot_read_beyond_the_physical_input() {
    let pattern = regex_compile(r"\(a\)\1", false, false).expect("backreference");
    assert!(re_match(&pattern, b"a", 0, usize::MAX, &DefaultSyntaxLookup, 0).is_none());
}
