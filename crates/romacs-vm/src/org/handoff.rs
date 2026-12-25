//! Lines whose reading the scanner leaves to the Lisp parser.
//!
//! Such a line can move the bounds of the elements around it, so
//! [`super::scanner_cache::ScanCache::hand_over`] gives up its whole section.
#![forbid(unsafe_code)]

use super::elements::{is_blank_line, is_clock_line, line_bounds, skip_indent, starts_with_ignore_ascii_case, trim_end_ws};
use super::{OrgInterrupted, OrgPoll};

/// Whether only the Lisp parser reads `line` right: a border of a `table.el`
/// table or a clock line out of the usual form.
pub(super) fn needs_lisp(line: &[u8]) -> bool {
    let rest = trim_end_ws(&line[skip_indent(line)..]);
    match rest.first() {
        Some(b'+') => is_table_el_border(rest),
        Some(b'c' | b'C') => starts_with_ignore_ascii_case(rest, b"clock:") && !(is_clock_line(line) && is_plain_clock(rest)),
        _ => false,
    }
}

/// Whether a line of `bytes` is blank but for a carriage return, which Lisp
/// takes for text inside an element and for a blank line below it.
pub(super) fn has_returned_blank(bytes: &[u8], poll: &mut OrgPoll<'_>) -> Result<bool, OrgInterrupted> {
    let mut pos = 0;
    while let Some(found) = memchr::memchr(b'\r', &bytes[pos..]) {
        poll.tick()?;
        let at = pos + found;
        let begin = memchr::memrchr(b'\n', &bytes[pos..at]).map_or(pos, |newline| pos + newline + 1);
        let (end, next) = line_bounds(bytes, at);
        if is_blank_line(&bytes[begin..end]) {
            return Ok(true);
        }
        pos = next;
    }
    Ok(false)
}

/// Whether `bytes` has an `#+end` without its colon, which closes a dynamic
/// block in Lisp.
pub(super) fn has_colonless_end(bytes: &[u8], poll: &mut OrgPoll<'_>) -> Result<bool, OrgInterrupted> {
    let mut pos = 0;
    while pos < bytes.len() {
        poll.tick()?;
        let (end, next) = line_bounds(bytes, pos);
        let line = &bytes[pos..end];
        if trim_end_ws(&line[skip_indent(line)..]).eq_ignore_ascii_case(b"#+end") {
            return Ok(true);
        }
        pos = next;
    }
    Ok(false)
}

/// Whether a block's `name` can match others: Lisp looks for the end of a block
/// in a list with the name as a regexp.
pub(super) fn is_pattern(name: &[u8]) -> bool {
    name.iter().any(|b| b".*+?[^$\\".contains(b))
}

/// Match `+--+---+`.
fn is_table_el_border(rest: &[u8]) -> bool {
    rest.len() > 2
        && rest.ends_with(b"+")
        && rest.iter().all(|b| matches!(b, b'+' | b'-'))
        && !rest.windows(2).any(|pair| pair == b"++")
}

/// Match `CLOCK: [STAMP]`, `CLOCK: [STAMP]--[STAMP] => H:MM` or `CLOCK: => H:MM`.
fn is_plain_clock(rest: &[u8]) -> bool {
    let value = &rest[b"CLOCK:".len()..];
    if is_duration(value) {
        return true;
    }
    let blanks = skip_indent(value);
    blanks > 0
        && after_stamp(&value[blanks..]).is_some_and(|after| {
            after.is_empty() || after.strip_prefix(b"--").and_then(after_stamp).is_some_and(is_duration)
        })
}

/// What follows the inactive timestamp that opens `text`.
fn after_stamp(text: &[u8]) -> Option<&[u8]> {
    let inner = text.strip_prefix(b"[")?;
    let close = memchr::memchr(b']', inner)?;
    let (stamp, after) = (&inner[..close], &inner[close + 1..]);
    let date = stamp.get(..10)?;
    let is_date = date.iter().enumerate().all(|(i, b)| if matches!(i, 4 | 7) { *b == b'-' } else { b.is_ascii_digit() });
    (is_date && matches!(stamp.get(10), None | Some(b' '))).then_some(after)
}

/// Match `[ \t]+=>[ \t]+[0-9]+:[0-9][0-9]`.
fn is_duration(text: &[u8]) -> bool {
    let Some(after) = text[skip_indent(text)..].strip_prefix(b"=>") else { return false };
    let time = &after[skip_indent(after)..];
    let digits = time.iter().take_while(|b| b.is_ascii_digit()).count();
    skip_indent(text) > 0
        && skip_indent(after) > 0
        && digits > 0
        && matches!(&time[digits..], [b':', tens, ones] if tens.is_ascii_digit() && ones.is_ascii_digit())
}
