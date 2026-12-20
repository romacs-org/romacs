//! Rebuild a hard line for the shared shaper. Neither measurement nor the
//! independent walker consults a retained line, break or glyph position.
use crate::bidi::Levels;
use crate::faces::{Faces, Fonts, Table};
use crate::line::{Direction, LineView, Lines, ViewScratch, ViewSpan};
use crate::shaping::ShapedLine;
use crate::window::Kept;
use romacs_font::FontResolver;
use romacs_layout_input::{Face, NoFont, SliceView, TextSlice, WindowSnapshot};

pub(super) struct Script {
    pub start: usize,
    pub levels: Levels,
    pub shaped: ShapedLine,
}

pub(super) struct Scripts<'a> {
    faces: Faces,
    table: Table<'a>,
    view: LineView,
}

pub(super) type Prefixes = Vec<[Option<std::rc::Rc<crate::line::PrefixScript>>; 2]>;

impl<'a> Scripts<'a> {
    pub fn prefixes(&mut self, snapshot: &WindowSnapshot, resolver: &mut FontResolver) -> Result<Prefixes, String> {
        snapshot.prefixes.iter().map(|run| {
            let [line, wrap] = [run.line.as_deref(), run.wrap.as_deref()].map(|p| match p {
                Some(romacs_layout_input::Prefix::Text(chars)) =>
                    crate::line::PrefixScript::new(chars, snapshot.bidi.enabled(), &mut self.table, &mut self.faces, &mut Fonts::Resolver(resolver)),
                _ => Ok(None),
            });
            Ok([line?, wrap?])
        }).collect()
    }

    pub fn new(faces: &'a [Face], no_font: &NoFont) -> Self {
        let mut realized = Faces::default();
        realized.set_no_font(no_font);
        Self { faces: realized, table: Table::new(faces), view: LineView::default() }
    }

    pub fn window(&mut self, snapshot: &WindowSnapshot, start: usize, text: &str, resolver: &mut FontResolver) -> Result<Option<Script>, String> {
        if !snapshot.bidi.enabled() || (snapshot.bidi.at(start) != Some(true) && crate::bidi::simple(text)?) { return Ok(None); }
        let mut fonts = Fonts::Resolver(resolver);
        Lines::from(snapshot, start).next(&mut self.view, &mut self.table, &mut self.faces, &mut fonts)?;
        let mut line = self.view.own(text)?;
        line.levels.take().map(|levels| {
            let shaped = ShapedLine::new(&line, &levels, &mut self.faces, &mut fonts)?;
            Ok(Script { start, levels, shaped })
        }).transpose()
    }

    /// A measurement supplies text and face runs without a window. Resolve
    /// direction afresh on each complete line of the supplied string.
    pub fn measure(&mut self, slice: &TextSlice, start: usize, text: &str, resolver: &mut FontResolver) -> Result<Option<ShapedLine>, String> {
        if crate::bidi::simple(text)? { return Ok(None); }
        let mut fonts = Fonts::Resolver(resolver);
        let mut kept = Kept { cache: &mut crate::rows::Cache::default(), faces: &mut self.faces, fonts: &mut fonts };
        let direction = Direction::Resolve { base: None, inhibit_bpa: false };
        let span = ViewSpan { direction, objects: &[], start, end: start + text.len(), has_newline: false, line_numbers: None };
        let _ = self.view.read_from_view(&SliceView::new(slice), span, &mut ViewScratch::default(), &mut vec![], &mut self.table, &mut kept)?;
        let line = self.view.own(text)?;
        line.levels.as_ref().map(|levels| ShapedLine::new(&line, levels, &mut self.faces, &mut fonts)).transpose()
    }
}
