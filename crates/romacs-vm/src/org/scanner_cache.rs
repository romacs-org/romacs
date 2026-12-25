//! O(log N) lazy block-close index and negative lookahead cache for
//! [`super::scanner`].
#![forbid(unsafe_code)]

use std::ops::Range;

use rustc_hash::FxHashMap;

use super::elements::{
    IndexedBlockKind, holds_latex_end, is_block_close, is_drawer_end, is_latex_env_close, line_bounds,
    parse_block_open, parse_drawer_open, parse_latex_env_open, skip_indent, starts_with_ignore_ascii_case,
    trim_end_ws,
};
use super::headline::headline_level;
use super::handoff::has_colonless_end;
use super::list_rows::ListRows;
use super::{OrgInterrupted, OrgPoll};

/// Max lines scanned directly before building the O(N) whole-slice block-end index.
const FAST_BLOCK_SCAN_LINES: usize = 32;

struct BlockEndIndex {
    headlines: Vec<usize>,
    dynamic_ends: Vec<(usize, usize)>,
    named_ends: FxHashMap<Vec<u8>, Vec<(usize, usize)>>,
}

impl BlockEndIndex {
    fn build(bytes: &[u8], poll: &mut OrgPoll<'_>) -> Result<Self, OrgInterrupted> {
        let mut headlines = Vec::new();
        let mut dynamic_ends = Vec::new();
        let mut named_ends: FxHashMap<Vec<u8>, Vec<(usize, usize)>> = FxHashMap::default();
        let mut cur = 0usize;
        while cur < bytes.len() {
            poll.tick()?;
            let (lend, lnext) = line_bounds(bytes, cur);
            let line = &bytes[cur..lend];
            if headline_level(line).is_some() {
                headlines.push(cur);
            } else {
                let trimmed = trim_end_ws(&line[skip_indent(line)..]);
                if trimmed.eq_ignore_ascii_case(b"#+end:") {
                    dynamic_ends.push((cur, lnext));
                } else if starts_with_ignore_ascii_case(trimmed, b"#+end_") {
                    named_ends.entry(trimmed[6..].to_ascii_lowercase()).or_default().push((cur, lnext));
                }
            }
            cur = lnext;
        }
        Ok(Self { headlines, dynamic_ends, named_ends })
    }

    fn find_close(
        &self,
        start: usize,
        end_limit: usize,
        kind: IndexedBlockKind,
        name: &[u8],
    ) -> Option<(usize, usize)> {
        let hl_idx = self.headlines.partition_point(|&h| h < start);
        let bound = self.headlines.get(hl_idx).copied().unwrap_or(end_limit).min(end_limit);
        let entries: &[(usize, usize)] = if kind == IndexedBlockKind::Dynamic {
            &self.dynamic_ends
        } else {
            self.named_ends.get(&name.to_ascii_lowercase())?.as_slice()
        };
        let pos_i = entries.partition_point(|&(p, _)| p < start);
        let &(close_pos, close_next) = entries.get(pos_i)?;
        (close_pos < bound).then_some((close_pos, close_next.min(end_limit)))
    }
}

/// The text a search last went through for a close without finding one.  Text
/// is not always read forwards: a list's items are read once the list is.
#[derive(Default)]
struct Missing(Range<usize>);

impl Missing {
    fn covers(&self, start: usize) -> bool {
        self.0.contains(&start)
    }

    fn note(&mut self, searched: Range<usize>) {
        let start = if self.0.end == searched.end { self.0.start.min(searched.start) } else { searched.start };
        self.0 = start..searched.end;
    }
}

/// Reusable scanner cache anchored to one root byte slice so deeply nested
/// blocks find their closing lines in O(log N) after a single O(N) pass.
#[derive(Default)]
pub(crate) struct ScanCache {
    missing_drawer_end: Missing,
    missing_dynamic_end: Missing,
    /// No block ends here, whatever its name.
    missing_block_ends: Missing,
    missing_blocks: FxHashMap<Vec<u8>, Missing>,
    missing_latex_ends: Missing,
    missing_latex: FxHashMap<Vec<u8>, Missing>,
    block_ends: Option<BlockEndIndex>,
    /// The rows of the list whose item is being read.
    pub(super) item_rows: Option<ListRows>,
    lisp_only: bool,
    colonless_end: Option<bool>,
}

impl ScanCache {
    /// Give the text of this scan up to the Lisp parser.
    pub(super) fn hand_over(&mut self) {
        self.lisp_only = true;
    }

    /// Give the text up if an `#+end` in it could close a dynamic block.
    pub(super) fn meet_dynamic_block(&mut self, root_bytes: &[u8], poll: &mut OrgPoll<'_>) -> Result<(), OrgInterrupted> {
        let found = match self.colonless_end {
            Some(found) => found,
            None => *self.colonless_end.insert(has_colonless_end(root_bytes, poll)?),
        };
        self.lisp_only |= found;
        Ok(())
    }

    /// Whether the scan met a line that only the Lisp parser reads right.
    pub(crate) fn is_handed_over(&self) -> bool {
        self.lisp_only
    }

    /// Whether a drawer whose contents start at `start` is known to have no end.
    pub(super) fn drawer_unclosed(&self, start: usize) -> bool {
        self.missing_drawer_end.covers(start)
    }

    /// Note that no drawer ends in `searched`, down to the end of its section.
    pub(super) fn mark_drawer_unclosed(&mut self, searched: Range<usize>) {
        self.missing_drawer_end.note(searched);
    }

    fn block_unclosed(&self, kind: IndexedBlockKind, name: &[u8], start: usize) -> bool {
        if kind == IndexedBlockKind::Dynamic {
            return self.missing_dynamic_end.covers(start);
        }
        self.missing_block_ends.covers(start) || named_unclosed(&self.missing_blocks, name, start)
    }

    fn mark_block_unclosed(&mut self, kind: IndexedBlockKind, name: &[u8], saw_any: bool, searched: Range<usize>) {
        let missing = if kind == IndexedBlockKind::Dynamic {
            &mut self.missing_dynamic_end
        } else if saw_any {
            self.missing_blocks.entry(name.to_ascii_lowercase()).or_default()
        } else {
            &mut self.missing_block_ends
        };
        missing.note(searched);
    }

    fn latex_unclosed(&self, env: &[u8], start: usize) -> bool {
        self.missing_latex_ends.covers(start) || named_unclosed(&self.missing_latex, env, start)
    }

    fn mark_latex_unclosed(&mut self, env: &[u8], saw_any: bool, searched: Range<usize>) {
        let missing = if saw_any {
            self.missing_latex.entry(env.to_ascii_lowercase()).or_default()
        } else {
            &mut self.missing_latex_ends
        };
        missing.note(searched);
    }

    fn ensure_block_ends(
        &mut self,
        root_bytes: &[u8],
        poll: &mut OrgPoll<'_>,
    ) -> Result<&BlockEndIndex, OrgInterrupted> {
        if self.block_ends.is_none() {
            let built = BlockEndIndex::build(root_bytes, poll)?;
            return Ok(self.block_ends.insert(built));
        }
        if let Some(ref idx) = self.block_ends {
            return Ok(idx);
        }
        unreachable!("checked is_none above")
    }
}

fn named_unclosed(missing: &FxHashMap<Vec<u8>, Missing>, name: &[u8], start: usize) -> bool {
    !missing.is_empty() && missing.get(&name.to_ascii_lowercase()).is_some_and(|missing| missing.covers(start))
}

pub(super) fn find_block_close(
    root_bytes: &[u8],
    start: usize,
    end_limit: usize,
    kind: IndexedBlockKind,
    name: &[u8],
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Option<(usize, usize)>, OrgInterrupted> {
    if let Some(ref idx) = cache.block_ends {
        poll.tick()?;
        return Ok(idx.find_close(start, end_limit, kind, name));
    }
    let whole_root = end_limit == root_bytes.len();
    if whole_root && cache.block_unclosed(kind, name, start) {
        return Ok(None);
    }
    let slice = &root_bytes[..end_limit];
    let (mut cur, mut saw_any_end, mut lines) = (start, false, 0usize);
    while cur < slice.len() && lines < FAST_BLOCK_SCAN_LINES {
        poll.tick()?;
        let (lend, lnext) = line_bounds(slice, cur);
        let line = &slice[cur..lend];
        if headline_level(line).is_some() {
            if whole_root {
                cache.mark_block_unclosed(kind, name, saw_any_end, start..cur);
            }
            return Ok(None);
        }
        if is_block_close(line, kind, name) {
            return Ok(Some((cur, lnext)));
        }
        if !saw_any_end && starts_with_ignore_ascii_case(&line[skip_indent(line)..], b"#+end_") {
            saw_any_end = true;
        }
        cur = lnext;
        lines += 1;
    }
    if cur >= slice.len() {
        if whole_root {
            cache.mark_block_unclosed(kind, name, saw_any_end, start..cur);
        }
        return Ok(None);
    }
    let idx = cache.ensure_block_ends(root_bytes, poll)?;
    Ok(idx.find_close(start, end_limit, kind, name))
}

pub(super) fn find_drawer_close(
    root_bytes: &[u8],
    start: usize,
    end_limit: usize,
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Option<usize>, OrgInterrupted> {
    let whole_root = end_limit == root_bytes.len();
    if whole_root && cache.drawer_unclosed(start) {
        return Ok(None);
    }
    let slice = &root_bytes[..end_limit];
    let mut cur = start;
    while cur < slice.len() {
        poll.tick()?;
        let (lend, lnext) = line_bounds(slice, cur);
        let line = &slice[cur..lend];
        if is_drawer_end(line) {
            return Ok(Some(lnext));
        }
        if headline_level(line).is_some() {
            break;
        }
        cur = lnext;
    }
    if whole_root {
        cache.mark_drawer_unclosed(start..cur);
    }
    Ok(None)
}

pub(super) fn find_latex_close(
    root_bytes: &[u8],
    start: usize,
    end_limit: usize,
    env: &[u8],
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Option<usize>, OrgInterrupted> {
    let whole_root = end_limit == root_bytes.len();
    if whole_root && cache.latex_unclosed(env, start) {
        return Ok(None);
    }
    let slice = &root_bytes[..end_limit];
    let (mut cur, mut saw_any_end) = (start, false);
    while cur < slice.len() {
        poll.tick()?;
        let (lend, lnext) = line_bounds(slice, cur);
        let line = &slice[cur..lend];
        if is_latex_env_close(line, env) {
            return Ok(Some(lnext));
        }
        if headline_level(line).is_some() {
            break;
        }
        if !saw_any_end && holds_latex_end(line) {
            saw_any_end = true;
        }
        cur = lnext;
    }
    if whole_root {
        cache.mark_latex_unclosed(env, saw_any_end, start..cur);
    }
    Ok(None)
}

/// Where the block, drawer or environment opened by `line` ends, if closed.
pub(super) fn skip_enclosed_block(
    root_bytes: &[u8],
    lnext: usize,
    end_limit: usize,
    line: &[u8],
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Option<usize>, OrgInterrupted> {
    if let Some(env) = parse_latex_env_open(line) {
        return if is_latex_env_close(line, env) {
            Ok(Some(lnext))
        } else {
            find_latex_close(root_bytes, lnext, end_limit, env, cache, poll)
        };
    }
    skip_block_or_drawer(root_bytes, lnext, end_limit, line, cache, poll)
}

/// Where the block or drawer opened by `line` ends, if closed.  A list skips
/// these alone, a dynamic block without a name too.
pub(super) fn skip_block_or_drawer(
    root_bytes: &[u8],
    lnext: usize,
    end_limit: usize,
    line: &[u8],
    cache: &mut ScanCache,
    poll: &mut OrgPoll<'_>,
) -> Result<Option<usize>, OrgInterrupted> {
    let nameless = trim_end_ws(&line[skip_indent(line)..]).eq_ignore_ascii_case(b"#+begin:");
    let block = parse_block_open(line).map(|(kind, name, _)| (kind, name));
    if let Some((kind, name)) = block.or(nameless.then_some((IndexedBlockKind::Dynamic, &b""[..]))) {
        return Ok(find_block_close(root_bytes, lnext, end_limit, kind, name, cache, poll)?.map(|(_, a)| a));
    }
    if parse_drawer_open(line).is_some() {
        return find_drawer_close(root_bytes, lnext, end_limit, cache, poll);
    }
    Ok(None)
}
