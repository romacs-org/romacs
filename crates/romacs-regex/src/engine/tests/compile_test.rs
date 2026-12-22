//! The limits a pattern compiles under, and positions out of range.

use crate::engine::pattern::regex_compile;
use crate::engine::search::{re_match, re_search};
use crate::engine::syntax::DefaultSyntaxLookup;

#[test]
fn an_oversize_loop_alternative_or_group_number_is_too_big() {
    let long = "x".repeat(32_768);
    for source in [
        format!(r"\(?:{long}\)*"),
        format!(r"{long}\|y"),
        r"\(?2147483648:x\)".to_owned(),
    ] {
        let Err(error) = regex_compile(&source, false, false) else {
            panic!("accepted an unrepresentable operand");
        };
        assert_eq!(error.message, "Regular expression too big");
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
        assert_eq!(&regs.start[256..], &[-1, -1]);
        assert_eq!(&regs.end[256..], &[-1, -1]);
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
