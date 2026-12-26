//! Publish the boxes text asks for behind itself: the `romacs-block`
//! property, a `(romacs-block . PLIST)` or a list of them from the
//! outermost in. Pieces of text side by side show in one box while they
//! agree on its `:id`, or without one on the value itself. A box measures
//! nothing, so the text's rows are what they are without it, but for the
//! room its `:pad` keeps free around whole lines (`room.rs`).
use super::{Result, ShownText, Value, Vm, mini_window, shown_text::display_in};
use crate::coordinates::ByteOffset;
use crate::properties::Key;
use romacs_display_protocol::px;
use romacs_layout_input::{Block, BoxRoom, Extent, FaceHandle, Sides};
use romacs_store::Dir::Forward;
use rustc_hash::FxHashMap;
use std::ops::Range;

mod room;
use room::seen;
mod selected;

/// How many boxes can nest.
const NESTED: usize = 4;
const RADIUS: f32 = 8.0;
/// The most pixels a size can be; more is malformed.
const LARGEST: f64 = 1.0e6;
/// What a block's plist can hold.
const MEMBERS: [&str; 13] = [":id", ":face", ":edge", ":rail", ":radius", ":extent", ":left", ":inset-right", ":bleed", ":columns", ":rule", ":pad", ":motion"];
type Members = [Option<Value>; MEMBERS.len()];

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

/// One level of the piece before, and the block it goes on in.
type Joined = (Level, Option<usize>);

/// The text's own property, read as its display reads it.
struct Reader {
    window: Value,
    buffer: Value,
    deciding: Vec<Key>,
    mask: u64,
    part: Part,
    levels: FxHashMap<u64, Vec<Level>>,
}

/// What of the boxes is read. The highest value on a character paints, an
/// overlay's in place of the text's. The highest that says anything of room
/// keeps it, so an overlay without a `:pad` moves no text.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Part { Paint, Room, Both }

impl Part {
    /// LOOK as this part has it, if it does.
    fn of(self, look: &Block) -> Option<Block> {
        let paints = look.face.is_some() || look.rail.is_some() || look.rule.is_some();
        match self {
            Self::Both => Some(look.clone()),
            Self::Paint => paints.then(|| Block { room: BoxRoom::default(), ..look.clone() }),
            Self::Room => (look.room != BoxRoom::default()).then(|| Block { face: None, rail: None, rule: None, edge: false, columns: vec![], ..look.clone() }),
        }
    }
}

impl Vm {
    /// Give SHOWN, the text WINDOW shows of BUFFER, its blocks.
    pub(super) fn row_blocks(&mut self, window: Value, buffer: Value, shown: &mut ShownText) -> Result<()> {
        let key = Key::ROMACS_BLOCK.symbol();
        let range = shown.range.clone();
        if range.is_empty() || self.char_property_absent(buffer, key, range.clone()) { return Ok(()); }
        let mut reader = self.block_reader(window, buffer)?;
        // With no overlay the box that is drawn is the one that keeps room.
        if reader.mask == 0 && self.boxes_keep_room(window, buffer)? { reader.part = Part::Both; }
        let mut found = self.pieces(&mut reader, shown)?;
        self.selections(&mut reader, &mut found, shown)?;
        if reader.mask != 0 && self.keeps_room(window, buffer, &seen(shown))? {
            reader.part = Part::Room;
            found.extend(self.pieces(&mut reader, shown)?);
        }
        shown.blocks = self.shown_blocks(&reader, found, shown)?;
        Ok(())
    }

    /// Give SHOWN, text that a question asks about, its blocks that keep room:
    /// the others move nothing.
    pub(super) fn row_rooms(&mut self, window: Value, buffer: Value, shown: &mut ShownText) -> Result<()> {
        if self.boxless(buffer) || !self.keeps_room(window, buffer, &seen(shown))? { return Ok(()); }
        let mut reader = self.block_reader(window, buffer)?;
        reader.part = Part::Room;
        let found = self.pieces(&mut reader, shown)?;
        shown.blocks = self.shown_blocks(&reader, found, shown)?;
        Ok(())
    }

    /// The boxes on SHOWN's text, of the part that READER reads.
    fn pieces(&mut self, reader: &mut Reader, shown: &mut ShownText) -> Result<Vec<Open>> {
        let range = shown.range.clone();
        let mut found: Vec<Open> = vec![];
        let mut open: Vec<Joined> = vec![];
        for level in self.levels_before(reader, range.start, shown)? { open.push((level, None)); }
        let mut segment = 0;
        let mut at = next_shown(shown, &mut segment, range.start);
        let mut steps = 0usize;
        while at < range.end {
            if steps.is_multiple_of(1024) { self.native_poll_text()?; }
            steps += 1;
            let levels = self.block_levels(reader, at, shown)?;
            let next = self.block_boundary(reader, at, range.end)?;
            open = levels.into_iter().enumerate().map(|(depth, level)| {
                let before = open.get(depth).filter(|(last, _)| self.one_block(last, &level));
                let block = before.and_then(|(_, block)| *block).or_else(|| {
                    let mut look = reader.part.of(level.look.as_ref()?)?;
                    look.open[0] = before.is_some();
                    // One within a line lies over those of whole lines, a
                    // selected row's and its glow among them.
                    let depth = depth + usize::from(look.extent == Extent::Inline);
                    found.push(Open { depth, bytes: at..at, look });
                    Some(found.len() - 1)
                });
                if let Some(block) = block { found[block].bytes.end = next; }
                (level, block)
            }).collect();
            at = next_shown(shown, &mut segment, next);
        }
        self.leave_open(reader, &open, &mut found, range.end, shown)?;
        Ok(found)
    }

    fn block_reader(&mut self, window: Value, buffer: Value) -> Result<Reader> {
        let mut deciding = self.deciding_keys(Key::ROMACS_BLOCK.symbol())?;
        let mask = self.keys_overlay_mask(buffer, &deciding);
        // Of the text's runs, only those of a key it has end a piece.
        let runs = self.text(buffer)?.prop_store().props();
        deciding.retain(|&key| runs.has_prop_key(crate::store_val::store_key(key)));
        Ok(Reader { window, buffer, deciding, mask, part: Part::Paint, levels: FxHashMap::default() })
    }

    /// The levels of the last character before AT that is not hidden, for
    /// the block a window starts inside. An ellipsis is no character's: it
    /// goes with the text after it.
    fn levels_before(&mut self, reader: &mut Reader, at: usize, shown: &mut ShownText) -> Result<Vec<Level>> {
        self.seen_before(reader, at)?.map_or(Ok(vec![]), |before| self.block_levels(reader, before, shown))
    }

    /// Where the last character before AT that is not hidden is.
    fn seen_before(&mut self, reader: &Reader, at: usize) -> Result<Option<usize>> {
        let begv = self.shown_text(reader.buffer)?.accessible().start.0;
        let mut end = at;
        while end > begv {
            let before = self.shown_text(reader.buffer)?.char_start_before(end);
            if !self.hides_at(reader.window, reader.buffer, before)? { return Ok(Some(before)); }
            end = self.hidden_run_start(reader.window, reader.buffer, before, begv)?;
            self.native_poll_text()?;
        }
        Ok(None)
    }

    /// Where the first character from AT that is not hidden is.
    fn seen_from(&mut self, reader: &Reader, mut at: usize) -> Result<Option<usize>> {
        let zv = self.shown_text(reader.buffer)?.accessible().end.0;
        while at < zv && self.hides_at(reader.window, reader.buffer, at)? {
            at = self.hidden_run_end(reader.window, reader.buffer, at, zv)?;
            self.native_poll_text()?;
        }
        Ok((at < zv).then_some(at))
    }

    /// Mark the blocks OPEN at AT, the end of the text shown, that go on
    /// in the first character from there that is not hidden.
    fn leave_open(&mut self, reader: &mut Reader, open: &[Joined], found: &mut [Open], at: usize, shown: &mut ShownText) -> Result<()> {
        if open.is_empty() { return Ok(()); }
        // The last line shown ends with its newline, shown or not.
        let text = self.shown_text(reader.buffer)?;
        let at = at + usize::from(!text.newline_at(at - 1) && text.newline_at(at));
        let Some(at) = self.seen_from(reader, at)? else { return Ok(()) };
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

    /// Whether A and B, one depth of two pieces side by side, are one
    /// block: a malformed one is none, whatever its id.
    fn one_block(&self, a: &Level, b: &Level) -> bool {
        if a.look.is_none() || b.look.is_none() { return false; }
        a.value == b.value || (a.id != Value::NIL && b.id != Value::NIL && self.equal_text(a.id, b.id).unwrap_or(false))
    }

    /// The value the character at AT has for the part READER reads, but for a
    /// selection over it (`selections`).
    fn block_value(&self, reader: &Reader, at: usize) -> Result<Value> {
        let counts = |value| if reader.part == Part::Room { self.asks_room(value) } else { !self.selects(value) };
        Ok(self.char_property_at_byte_from(reader.buffer, at, Key::ROMACS_BLOCK.symbol(), Some(reader.window), Some(reader.mask), counts)?.0)
    }

    /// The boxes VALUE lists, from the outermost in.
    fn block_specs(&self, value: Value) -> Vec<Value> {
        let mut specs = match self.cons_pair_if(value) {
            Some((car, _)) if car == Key::ROMACS_BLOCK.symbol() => vec![value],
            Some(_) => self.list_values(value).unwrap_or_default(),
            None => vec![],
        };
        specs.truncate(NESTED);
        specs
    }

    /// The levels the character at AT asks for, each value read once.
    fn block_levels(&mut self, reader: &mut Reader, at: usize, shown: &mut ShownText) -> Result<Vec<Level>> {
        let value = self.block_value(reader, at)?;
        if value == Value::NIL { return Ok(vec![]); }
        if let Some(levels) = reader.levels.get(&value.0) { return Ok(levels.clone()); }
        self.note_read(value);
        let mut levels = vec![];
        for spec in self.block_specs(value) { levels.push(self.block_level(spec, shown)); }
        reader.levels.insert(value.0, levels.clone());
        Ok(levels)
    }

    /// The level SPEC, a `(romacs-block . PLIST)`, asks for.
    fn block_level(&mut self, spec: Value, shown: &mut ShownText) -> Level {
        let plist = self.cons_pair_if(spec).filter(|(car, _)| *car == Key::ROMACS_BLOCK.symbol()).and_then(|(_, plist)| self.list_values(plist).ok());
        let members = self.block_members(plist.as_deref().unwrap_or_default());
        let mut look = plist.filter(|plist| plist.len().is_multiple_of(2)).and_then(|_| self.block_look(&members, shown));
        if let Some(block) = &mut look {
            block.selected = self.selected_row(&members);
            // A selection keeps no room: a row must not move as it is selected.
            if block.selected.is_some() { look = Part::Paint.of(block); }
        }
        Level { value: spec, id: members[0].unwrap_or(Value::NIL), look }
    }

    fn block_symbol(&self, value: Value) -> Option<&str> {
        self.symbol_names.get(value.index_if(7)?.checked_sub(1)?).map(String::as_str)
    }

    /// PLIST's values for `MEMBERS`, each the first given; none for nil.
    fn block_members(&self, plist: &[Value]) -> Members {
        let mut given = [None; MEMBERS.len()];
        for pair in plist.chunks_exact(2) {
            let Some(name) = self.block_symbol(pair[0]) else { continue };
            if let Some(at) = MEMBERS.iter().position(|&member| member == name) { given[at].get_or_insert(pair[1]); }
        }
        given.map(|value| value.filter(|&value| value != Value::NIL))
    }

    /// The box MEMBERS describe; none when one is malformed, or it neither
    /// paints nor keeps room.
    fn block_look(&mut self, &[_, face, edge, rail, radius, extent, left, inset, bleed, columns, rule, pad, _]: &Members, shown: &mut ShownText) -> Option<Block> {
        let extent = match extent.map(|v| self.block_symbol(v)) {
            None | Some(Some("full")) => Extent::Full,
            Some(Some("fit")) => Extent::Fit,
            Some(Some("inline")) => Extent::Inline,
            Some(_) => return None,
        };
        let radius = radius.map_or(Some(RADIUS), |v| self.block_size(v))?;
        let bleed = match bleed {
            None => (0.0, [0.0; 2]),
            Some(v) => { let (h, v) = self.cons_pair_if(v).unwrap_or((v, v)); (self.block_reach(h)?, self.block_reaches(v)?) }
        };
        let left = self.block_width(left)?;
        let inset_right = self.block_width(inset)?;
        let columns = columns.map_or(Ok(vec![]), |v| self.list_values(v)).ok()?.into_iter().map(|v| self.block_width(Some(v))).collect::<Option<_>>()?;
        let pad = pad.map_or(Some(Sides::default()), |pad| self.block_sides(pad))?;
        let room = BoxRoom { pad, ..BoxRoom::default() };
        let [face, rail, rule] = [face, rail, rule].map(|face| face.map(|face| self.block_face(face, shown)));
        (face.is_some() || rail.is_some() || rule.is_some() || room != BoxRoom::default()).then_some(Block {
            bytes: 0..0, depth: 0, face, edge: edge.is_some(), rail, extent, radius, left, inset_right, bleed, room, columns, rule, open: [false; 2], selected: None,
        })
    }

    fn block_face(&mut self, face: Value, shown: &mut ShownText) -> FaceHandle {
        self.note_read(face);
        self.face_handle(self.face_table(&shown.table), &mut shown.merged, face)
    }

    /// VALUE as a size in pixels.
    fn block_size(&self, value: Value) -> Option<f32> {
        self.number_value(value).filter(|size| (0.0..=LARGEST).contains(size)).map(px::narrow)
    }

    /// VALUE as how far a box reaches past its text, or, negative, stands
    /// inside it.
    fn block_reach(&self, value: Value) -> Option<f32> {
        self.number_value(value).filter(|size| (-LARGEST..=LARGEST).contains(size)).map(px::narrow)
    }

    /// VALUE as how far a box reaches up and down: one number for both, or
    /// `(UP . DOWN)`.
    fn block_reaches(&self, value: Value) -> Option<[f32; 2]> {
        let (up, down) = self.cons_pair_if(value).unwrap_or((value, value));
        Some([self.block_reach(up)?, self.block_reach(down)?])
    }

    /// VALUE as the width a `(space :width VALUE)` has: a number of the
    /// frame's columns, or one of pixels in a list.
    fn block_width(&self, value: Option<Value>) -> Option<f32> {
        let Some(value) = value else { return Some(0.0) };
        let (number, unit) = match self.cons_pair_if(value) {
            Some((pixels, rest)) => ((rest == Value::NIL).then_some(pixels)?, 1),
            None => (value, self.window_state.column),
        };
        let width = self.number_value(number)? * f64::from(unit);
        (0.0..=LARGEST).contains(&width).then(|| px::signed(px::truncate64(width)))
    }

    /// FOUND, in buffer bytes, as the blocks SHOWN's text shows: the outer
    /// ones first, and none whose text is all hidden.
    fn shown_blocks(&mut self, reader: &Reader, mut found: Vec<Open>, shown: &ShownText) -> Result<Vec<Block>> {
        found.sort_by_key(|open| open.depth);
        let mut blocks = Vec::with_capacity(found.len());
        for Open { depth, bytes, look } in found {
            let at = shown.display_byte(bytes.start)..shown.display_byte(bytes.end);
            if at.is_empty() || self.all_hidden(reader, &at, shown)? { continue; }
            blocks.push(Block { bytes: at, depth: u8::try_from(depth).unwrap_or(u8::MAX), ..look });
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

/// The first byte from AT of the buffer whose character SHOWN's text shows,
/// or shows a string at; its range's end when none does. SEGMENT is where
/// the last answer was, so a walk reads each segment once.
fn next_shown(shown: &ShownText, segment: &mut usize, at: usize) -> usize {
    let Some(segments) = shown.segments.as_deref() else { return at };
    while let Some(passed) = segments.get(*segment) && (if passed.string { passed.buffer < at } else { passed.buffer + passed.len <= at }) {
        *segment += 1;
    }
    segments.get(*segment).map_or(shown.range.end, |next| next.buffer.max(at))
}

/// Move BLOCKS, on the text SEGMENTS spliced strings into, to where they
/// are in the spliced one, LEN bytes long.
pub(super) fn splice(blocks: &mut [Block], segments: &[mini_window::Segment], len: usize) {
    for block in blocks {
        let [start, end] = [block.bytes.start, block.bytes.end].map(|at| display_in(segments, at).unwrap_or(len));
        block.bytes = start..end;
    }
}
