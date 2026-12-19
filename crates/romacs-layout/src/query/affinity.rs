//! An editable split on the row containing POS, in current window geometry.
use super::{Kept, Pass, Reply, Walk, line_start};

impl Pass<'_, '_> {
    pub(super) fn split(&mut self, kept: &mut Kept, win_start: usize, pos: usize, before: bool) -> Result<Reply, String> {
        let start = line_start(self.view, pos).max(win_start.min(pos));
        let mut handle = self.read_line(kept, start, self.view.bounds().end, true, Some(pos))?;
        let (line, _) = handle.sample(0, kept);
        if line.levels.is_none() { return Ok(Reply::Split(None)); }
        let at = pos - handle.start;
        // At a soft wrap the upstream stop belongs to the preceding row.
        let owner = if before { at.saturating_sub(1) } else { at };
        let index = handle.row_holding(owner, kept)?;
        let Some(row) = handle.row(index, kept)? else { return Ok(Reply::Split(None)) };
        let mut walk = Walk { line: &line, context: &handle.context, faces: kept.faces, fonts: kept.fonts.reborrow() };
        Ok(Reply::Split(walk.split_boundary(&row, at, before)?.map(|mut split| {
            split.cell += handle.start;
            split.point += handle.start;
            split
        })))
    }
}
