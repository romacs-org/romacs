//! Treat a prefix as a separate directional string. Its cells use the
//! regular shaper, without creating any buffer positions or caret stops.
use super::{Faces, Fonts, LineView, Table};
use crate::{line::Direction, shaping::{ShapedCell, ShapedLine}};
use romacs_layout_input::{FaceHandle, FaceRun};
use std::rc::Rc;

#[derive(Debug)]
pub(crate) struct Script {
    order: Vec<(usize, usize)>,
    shaped: ShapedLine,
}

impl Script {
    pub(crate) fn new(chars: &[(char, FaceHandle)], table: &mut Table, faces: &mut Faces, fonts: &mut Fonts<'_>) -> Result<Option<Rc<Self>>, String> {
        if chars.iter().all(|(ch, _)| ch.is_ascii()) { return Ok(None); }
        let text: String = chars.iter().map(|&(ch, _)| ch).collect();
        if crate::bidi::simple(&text)? { return Ok(None); }
        let mut view = LineView::default();
        view.reset(0, text.len(), false, table, faces, fonts)?;
        view.direction = Direction::Resolve { base: None, inhibit_bpa: false };
        for ((at, ch), &(_, face)) in text.char_indices().zip(chars) {
            let run = FaceRun { bytes: at..at + ch.len_utf8(), face };
            view.push_run(&run, text.len(), false, table, faces, fonts)?;
        }
        let line = view.own(&text)?;
        let Some(levels) = &line.levels else { return Ok(None) };
        let shaped = ShapedLine::new(&line, levels, faces, fonts)?;
        let mut cells = Vec::new();
        let mut end = 0;
        for (i, (byte, ch)) in text.char_indices().enumerate() {
            if byte < end { continue; }
            cells.push((i, byte));
            end = shaped.cell(byte).map_or(byte + ch.len_utf8(), |c| c.end);
        }
        let starts: Vec<_> = cells.iter().map(|&(_, byte)| byte).collect();
        let indices = levels.order(&text, 0..text.len(), &starts)?.indices;
        let order = indices.into_iter().map(|i| cells[i]).collect();
        Ok(Some(Rc::new(Self { order, shaped })))
    }

    pub(super) fn bytes(&self) -> usize {
        size_of_val(self) + size_of_val(self.order.as_slice()) + self.shaped.bytes()
    }

    /// The walker advances from the right edge on an RTL line. Reverse
    /// the traversal, keeping the prefix's physical order unchanged.
    pub(crate) fn cells<'a, T: Copy>(script: Option<&'a Self>, chars: &[T], rtl: bool, mut put: impl FnMut(T, Option<&'a ShapedCell>) -> bool) {
        let n = script.map_or(chars.len(), |s| s.order.len());
        for i in 0..n {
            let i = if rtl { n - 1 - i } else { i };
            let (index, shape) = script.map_or((i, None), |s| {
                let (index, byte) = s.order[i];
                (index, s.shaped.cell(byte))
            });
            if !put(chars[index], shape) { break; }
        }
    }
}
