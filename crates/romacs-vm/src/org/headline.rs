//! The line of an Org headline: its stars, keyword, priority, title and tags.
#![forbid(unsafe_code)]

use std::ops::Range;

use super::Config;
use super::elements::{skip_indent, trim_end_ws};

/// Parsed fields of an Org headline line.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct HeadlineData {
    pub(crate) level: u8,
    pub(crate) pre_blank: usize,
    pub(crate) stars: Range<usize>,
    pub(crate) todo: Option<(Range<usize>, bool)>,
    pub(crate) priority: Option<(Range<usize>, u8)>,
    pub(crate) commented: Option<Range<usize>>,
    pub(crate) title: Range<usize>,
    pub(crate) tags: Option<Range<usize>>,
    pub(crate) tag_ranges: Vec<Range<usize>>,
    pub(crate) line_end: usize,
}

/// If `line` is an Org headline (`^\*+ `), return its star count clamped to `u8::MAX`.
#[inline]
pub(crate) fn headline_level(line: &[u8]) -> Option<u8> {
    if line.first().copied() != Some(b'*') {
        return None;
    }
    let mut stars = 1usize;
    while stars < line.len() && line[stars] == b'*' {
        stars += 1;
    }
    (stars < line.len() && line[stars] == b' ').then_some(u8::try_from(stars).unwrap_or(u8::MAX))
}

/// Parse an Org headline line into [`HeadlineData`].
pub(crate) fn parse_headline(line: &[u8], line_start: usize, cfg: &Config) -> Option<HeadlineData> {
    let level = headline_level(line)?;
    let star_count = usize::from(level);
    let stars = line_start..line_start + star_count;
    let mut cur = star_count + skip_indent(&line[star_count..]);
    let todo = parse_headline_todo(line, cur, line_start, cfg);
    if let Some((ref r, _)) = todo {
        cur = r.end - line_start;
        cur += skip_indent(&line[cur..]);
    }
    let priority = parse_headline_priority(line, cur, line_start);
    if let Some((ref r, _)) = priority {
        cur = r.end - line_start;
        if cur < line.len() && line[cur] == b' ' {
            cur += 1;
        }
    }
    let commented = parse_headline_comment(line, cur, line_start);
    if let Some(ref r) = commented {
        cur = r.end - line_start;
        cur += skip_indent(&line[cur..]);
    }
    let (title_end_rel, tags, tag_ranges) = parse_headline_tags(line, cur, line_start);
    let title_end_rel = title_end_rel.max(cur);
    let title_start_rel = cur + skip_indent(&line[cur..title_end_rel]);
    let trimmed_end = trim_end_ws(&line[title_start_rel..title_end_rel]).len() + title_start_rel;
    Some(HeadlineData {
        level,
        pre_blank: 0,
        stars,
        todo,
        priority,
        commented,
        title: (line_start + title_start_rel)..(line_start + trimmed_end),
        tags,
        tag_ranges,
        line_end: line_start + line.len(),
    })
}

fn parse_headline_todo(line: &[u8], cur: usize, base: usize, cfg: &Config) -> Option<(Range<usize>, bool)> {
    let rest = &line[cur..];
    if rest.is_empty() {
        return None;
    }
    let word_end = rest.iter().position(|&b| b == b' ').unwrap_or(rest.len());
    let word = &rest[..word_end];
    if cfg.todo_keywords.iter().any(|k| k.as_bytes() == word) {
        return Some(((base + cur)..(base + cur + word_end), false));
    }
    if cfg.done_keywords.iter().any(|k| k.as_bytes() == word) {
        return Some(((base + cur)..(base + cur + word_end), true));
    }
    None
}

fn parse_headline_priority(line: &[u8], cur: usize, base: usize) -> Option<(Range<usize>, u8)> {
    let rest = &line[cur..];
    if rest.len() < 4 || rest[0] != b'[' || rest[1] != b'#' {
        return None;
    }
    if rest[3] == b']' {
        let val = match rest[2] {
            b'A'..=b'Z' => rest[2],
            b'0'..=b'9' => rest[2] - b'0',
            _ => return None,
        };
        return Some(((base + cur)..(base + cur + 4), val));
    }
    if rest.len() >= 5 && rest[4] == b']' {
        let val = match (rest[2], rest[3]) {
            (b'1'..=b'5', b'0'..=b'9') | (b'6', b'0'..=b'4') => (rest[2] - b'0') * 10 + (rest[3] - b'0'),
            _ => return None,
        };
        return Some(((base + cur)..(base + cur + 5), val));
    }
    None
}

fn parse_headline_comment(line: &[u8], cur: usize, base: usize) -> Option<Range<usize>> {
    let rest = &line[cur..];
    if rest.starts_with(b"COMMENT") && (rest.len() == 7 || rest[7] == b' ') {
        return Some((base + cur)..(base + cur + 7));
    }
    None
}

fn parse_headline_tags(line: &[u8], title_start: usize, base: usize) -> (usize, Option<Range<usize>>, Vec<Range<usize>>) {
    let trimmed = trim_end_ws(line);
    let end = trimmed.len();
    if end < title_start + 3 || trimmed[end - 1] != b':' {
        return (end.max(title_start), None, Vec::new());
    }
    let mut i = end - 1;
    let mut colon_positions = vec![i];
    while i > title_start {
        i -= 1;
        let b = trimmed[i];
        if b == b':' {
            colon_positions.push(i);
            if i > 0 && matches!(trimmed[i - 1], b' ' | b'\t') {
                if i + 2 < end {
                    colon_positions.reverse();
                    let mut ranges = Vec::with_capacity(colon_positions.len() - 1);
                    for pair in colon_positions.windows(2) {
                        ranges.push((base + pair[0] + 1)..(base + pair[1]));
                    }
                    return (i, Some((base + i)..(base + end)), ranges);
                }
                break;
            }
        } else if !is_tag_byte(b) {
            break;
        }
    }
    (end, None, Vec::new())
}

#[inline]
fn is_tag_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'@' | b'#' | b'%') || !b.is_ascii()
}
