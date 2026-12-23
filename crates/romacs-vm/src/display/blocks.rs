//! Publish the boxes text asks for behind itself: the `romacs-block`
//! property, a `(romacs-block . PLIST)` or a list of them from the
//! outermost in. Pieces of text side by side show in one box while they
//! agree on its `:id`, or without one on the value itself. A box measures
//! nothing, so the text's rows are what they are without it.
use super::{Result, ShownText, Value, Vm, mini_window, shown_text::display_in};
use crate::coordinates::ByteOffset;
use crate::properties::Key;
use romacs_display_protocol::px;
use romacs_layout_input::{Block, Extent, FaceHandle, StretchWidth};
use romacs_store::Dir::Forward;
use rustc_hash::FxHashMap;
use std::ops::Range;

/// How many boxes can nest.
const NESTED: usize = 4;
const RADIUS: f32 = 8.0;

/// What one level of a property value asks for: its own value, its `:id`
/// (nil without one), and the box; none for a malformed one.
#[derive(Clone)]
struct Level {
    value: Value,
    id: Value,
    look: Option<Block>,
}

/// A block as its text is walked: how deep it nests, its buffer bytes and
/// the box of its first piece.
struct Open {
    depth: usize,
    bytes: Range<usize>,
    look: Block,
}

/// The text's own property, read as its display reads it.
struct Reader {
    window: Value,
    buffer: Value,
    deciding: Vec<Key>,
    mask: u64,
    levels: FxHashMap<u64, Vec<Level>>,
}

impl Vm {
    /// Give SHOWN, the text WINDOW shows of BUFFER, its blocks.
    pub(super) fn row_blocks(&mut self, window: Value, buffer: Value, shown: &mut ShownText) -> Result<()> {
        let key = Key::ROMACS_BLOCK.symbol();
        let range = shown.range.clone();
        if range.is_empty() || self.char_property_absent(buffer, key, range.clone()) { return Ok(()); }
        let deciding = self.deciding_keys(key)?;
        let mask = self.keys_overlay_mask(buffer, &deciding);
        let mut reader = Reader { window, buffer, deciding, mask, levels: FxHashMap::default() };
        let mut found: Vec<Open> = vec![];
        // The levels of the piece before, and the block each goes on in.
        let mut open: Vec<(Level, Option<usize>)> = vec![];
        for level in self.levels_before(&mut reader, range.start, shown)? { open.push((level, None)); }
        let mut at = range.start;
        let mut steps = 0usize;
        while at < range.end {
            if steps.is_multiple_of(1024) { self.native_poll_text()?; }
            steps += 1;
            let levels = self.block_levels(&mut reader, at, shown)?;
            let next = self.block_boundary(&reader, at, range.end)?;
            open = levels.into_iter().enumerate().map(|(depth, level)| {
                let before = open.get(depth).filter(|(last, _)| self.one_block(last, &level));
                let block = before.and_then(|(_, block)| *block).or_else(|| {
                    let mut look = level.look.clone()?;
                    look.open[0] = before.is_some();
                    found.push(Open { depth, bytes: at..at, look });
                    Some(found.len() - 1)
                });
                if let Some(block) = block { found[block].bytes.end = next; }
                (level, block)
            }).collect();
            at = next;
        }
        self.leave_open(&mut reader, &open, &mut found, range.end, shown)?;
        shown.blocks = self.shown_blocks(&reader, found, shown)?;
        Ok(())
    }

    /// The levels of the character before AT, for the block a window
    /// starts inside.
    fn levels_before(&mut self, reader: &mut Reader, at: usize, shown: &mut ShownText) -> Result<Vec<Level>> {
        let text = self.shown_text(reader.buffer)?;
        if at <= text.accessible().start.0 { return Ok(vec![]); }
        let before = text.char_start_before(at);
        self.block_levels(reader, before, shown)
    }

    /// Mark the blocks OPEN at AT, the end of the text shown, that go on
    /// in the character there.
    fn leave_open(&mut self, reader: &mut Reader, open: &[(Level, Option<usize>)], found: &mut [Open], at: usize, shown: &mut ShownText) -> Result<()> {
        if open.is_empty() || at >= self.shown_text(reader.buffer)?.accessible().end.0 { return Ok(()); }
        let after = self.block_levels(reader, at, shown)?;
        for ((last, block), level) in open.iter().zip(&after) {
            if let Some(block) = block { found[*block].look.open[1] = self.one_block(last, level); }
        }
        Ok(())
    }

    fn block_boundary(&self, reader: &Reader, at: usize, end: usize) -> Result<usize> {
        let (at, end) = (ByteOffset(at), ByteOffset(end));
        Ok(if self.text(reader.buffer)?.multibyte() {
            self.char_boundary(reader.buffer, Forward, (at, end), Some(&reader.deciding), reader.mask)?
        } else { self.next_property_boundary(reader.buffer, at, end)? }.0)
    }

    /// Whether A and B, one depth of two pieces side by side, are one block.
    fn one_block(&self, a: &Level, b: &Level) -> bool {
        a.value == b.value || (a.id != Value::NIL && b.id != Value::NIL && self.equal_text(a.id, b.id).unwrap_or(false))
    }

    /// The levels the character at AT asks for, each value read once.
    fn block_levels(&mut self, reader: &mut Reader, at: usize, shown: &mut ShownText) -> Result<Vec<Level>> {
        let (value, _) = self.char_property_at_byte_masked(reader.buffer, at, Key::ROMACS_BLOCK.symbol(), Some(reader.window), Some(reader.mask))?;
        if value == Value::NIL { return Ok(vec![]); }
        if let Some(levels) = reader.levels.get(&value.0) { return Ok(levels.clone()); }
        self.note_read(value);
        let head = Key::ROMACS_BLOCK.symbol();
        let specs = match self.cons_pair_if(value) {
            Some((car, _)) if car == head => vec![value],
            Some(_) => self.list_values(value).unwrap_or_default(),
            None => vec![],
        };
        let mut levels = vec![];
        for spec in specs.into_iter().take(NESTED) {
            let plist = self.cons_pair_if(spec).filter(|(car, _)| *car == head).and_then(|(_, plist)| self.list_values(plist).ok());
            let id = plist.as_deref().and_then(|plist| self.block_member(plist, ":id")).unwrap_or(Value::NIL);
            let look = plist.and_then(|plist| self.block_look(reader.window, &plist, shown));
            levels.push(Level { value: spec, id, look });
        }
        reader.levels.insert(value.0, levels.clone());
        Ok(levels)
    }

    fn block_symbol(&self, value: Value) -> Option<&str> {
        self.symbol_names.get(value.index_if(7)?.checked_sub(1)?).map(String::as_str)
    }

    /// PLIST's value for the keyword NAME, when it has one.
    fn block_member(&self, plist: &[Value], name: &str) -> Option<Value> {
        plist.chunks_exact(2).find(|pair| self.block_symbol(pair[0]) == Some(name)).map(|pair| pair[1])
    }

    /// The box PLIST describes; none when a value in it is malformed or
    /// nothing in it paints.
    fn block_look(&mut self, window: Value, plist: &[Value], shown: &mut ShownText) -> Option<Block> {
        if plist.len() % 2 == 1 { return None; }
        let [face, edge, rail, radius, extent, left, inset, bleed] =
            [":face", ":edge", ":rail", ":radius", ":extent", ":left", ":inset-right", ":bleed"]
                .map(|name| self.block_member(plist, name).filter(|&v| v != Value::NIL));
        let extent = match extent.map(|v| self.block_symbol(v)) {
            None | Some(Some("full")) => Extent::Full,
            Some(Some("fit")) => Extent::Fit,
            Some(Some("inline")) => Extent::Inline,
            Some(_) => return None,
        };
        let radius = radius.map_or(Some(RADIUS), |v| self.block_size(v))?;
        let bleed = match bleed {
            None => (0.0, 0.0),
            Some(v) => { let (h, v) = self.cons_pair_if(v)?; (self.block_size(h)?, self.block_size(v)?) }
        };
        let left = self.block_width(window, left)?;
        let inset_right = self.block_width(window, inset)?;
        let [face, rail] = [face, rail].map(|face| face.map(|face| self.block_face(face, shown)));
        (face.is_some() || rail.is_some()).then_some(Block {
            bytes: 0..0, face, edge: edge.is_some(), rail, extent, radius, left, inset_right, bleed, open: [false; 2],
        })
    }

    fn block_face(&mut self, face: Value, shown: &mut ShownText) -> FaceHandle {
        self.note_read(face);
        self.face_handle(self.face_table(&shown.table), &mut shown.merged, face)
    }

    /// VALUE as a size in pixels.
    fn block_size(&self, value: Value) -> Option<f32> {
        self.number_value(value).filter(|size| size.is_finite() && *size >= 0.0).map(px::narrow)
    }

    /// VALUE as the width a `(space :width VALUE)' of WINDOW's text has:
    /// a number of columns, or one of pixels in a list.
    fn block_width(&mut self, window: Value, value: Option<Value>) -> Option<f32> {
        let Some(value) = value else { return Some(0.0) };
        let number = self.cons_pair_if(value).filter(|(_, rest)| *rest == Value::NIL).map_or(value, |(pixels, _)| pixels);
        if self.block_size(number)? == 0.0 { return Some(0.0); }
        let [space, width] = ["space", ":width"].map(|name| crate::prim::Leaf::new(self).intern(name));
        let spec = self.list_value(&[space, width, value]);
        let specs = self.list_value(&[spec]);
        match crate::prim::Leaf::new(self).row_stretches(window, specs, None).ok()?.into_iter().next()?? {
            StretchWidth::Width { width, .. } => Some(px::signed(width)),
            StretchWidth::AlignTo(_) => None,
        }
    }

    /// FOUND, in buffer bytes, as the blocks SHOWN's text shows: the outer
    /// ones first, and none whose text is all hidden.
    fn shown_blocks(&mut self, reader: &Reader, mut found: Vec<Open>, shown: &ShownText) -> Result<Vec<Block>> {
        found.sort_by_key(|open| open.depth);
        let mut blocks = Vec::with_capacity(found.len());
        for Open { bytes, look, .. } in found {
            let at = shown.display_byte(bytes.start)..shown.display_byte(bytes.end);
            if at.is_empty() || self.all_hidden(reader, &at, shown)? { continue; }
            blocks.push(Block { bytes: at, ..look });
        }
        Ok(blocks)
    }

    /// Whether SHOWN's display bytes BYTES are only what stands for
    /// invisible text: its ellipsis, or a string beside it.
    fn all_hidden(&mut self, reader: &Reader, bytes: &Range<usize>, shown: &ShownText) -> Result<bool> {
        let Some(segments) = shown.segments.as_deref() else { return Ok(false) };
        let first = segments.partition_point(|s| s.display + s.len <= bytes.start);
        for segment in segments[first..].iter().take_while(|s| s.display < bytes.end).filter(|s| s.len > 0) {
            if !segment.string || segment.buffer >= shown.range.end { return Ok(false); }
            let (value, _) = self.char_property_at_byte_masked(reader.buffer, segment.buffer, Key::INVISIBLE.symbol(), Some(reader.window), None)?;
            if value == Value::NIL || crate::prim::Leaf::new(self).invisible_kind(value).map_err(crate::forwarded::fault_text)? == 0 { return Ok(false); }
        }
        Ok(true)
    }
}

/// Move BLOCKS, on the text SEGMENTS spliced strings into, to where they
/// are in the spliced one, LEN bytes long.
pub(super) fn splice(blocks: &mut [Block], segments: &[mini_window::Segment], len: usize) {
    for block in blocks {
        let [start, end] = [block.bytes.start, block.bytes.end].map(|at| display_in(segments, at).unwrap_or(len));
        block.bytes = start..end;
    }
}
