//! Bounded-horizon regex search and match directly over `romacs_store::Text`
//! chunks, eliminating the duplicate `SearchView`/`GapText` buffer copy.
use crate::{line_events::Registers, regexp::SEARCH_MARGIN, text_access::TextRef};
use romacs_core::bidi;
use romacs_regex::{self as regex, Answer, CompiledPattern, Facts, Found, Quit, Stop};
use romacs_store::{Cursor, Slice, Text};
use std::cell::RefCell;
use std::ops::Range;

#[inline]
fn store_slice_bytes(slice: Slice<'_>, multibyte: bool) -> Option<&[u8]> {
    match slice {
        Slice::Utf8(s) => Some(s.as_bytes()),
        Slice::Verbatim(b) => Some(b),
        Slice::Raw(b) if !multibyte => Some(b),
        Slice::Raw(_) => None,
    }
}

/// Borrow the non-expanded chunk holding AT clipped to `low..high`.
#[inline]
pub(crate) fn clipped_chunk<'a>(cur: &mut Cursor<'a>, low: usize, high: usize, at: usize) -> Option<(&'a [u8], usize, usize)> {
    let (raw, start) = cur.internal_bytes_at(at)?;
    let (lo, hi) = (start.max(low), (start + raw.len()).min(high));
    Some((&raw[lo - start..hi - start], lo, hi))
}

/// Visit GNU internal byte segments of RANGE in order; stops early if F returns false.
pub(crate) fn visit_internal(cur: &mut Cursor<'_>, range: Range<usize>, mb: bool, mut f: impl FnMut(&[u8]) -> bool) -> bool {
    match cur.visit_internal_bytes(range.clone(), &mut f) {
        Ok(done) => done,
        Err(at) => {
            let mut tmp = Vec::new();
            for (slice, _) in cur.chunks_in(at..range.end) {
                if let Some(b) = store_slice_bytes(slice, mb) {
                    if !f(b) { return false; }
                } else if let Slice::Raw(b) = slice {
                    tmp.clear();
                    crate::text::append_multibyte_octets(&mut tmp, b);
                    if !f(&tmp) { return false; }
                }
            }
            true
        }
    }
}

/// Snap AT down to a character boundary inside `low..=high`.
pub(crate) fn floor_boundary(text: &Text, cur: &mut Cursor<'_>, low: usize, high: usize, at: usize) -> usize {
    let at = at.clamp(low, high);
    if at == low || at == high || !text.is_multibyte() { return at; }
    if let Some((bytes, start)) = cur.internal_bytes_at(at) {
        let mut p = at;
        while p > low && p > start && (bytes[p - start] & 0xC0) == 0x80 { p -= 1; }
        return p;
    }
    text.byte_of_char(text.char_of_byte(at)).max(low)
}

/// Snap AT up to a character boundary inside `low..=high`.
pub(crate) fn ceil_boundary(text: &Text, cur: &mut Cursor<'_>, low: usize, high: usize, at: usize) -> usize {
    let at = at.clamp(low, high);
    if at == low || at == high || !text.is_multibyte() { return at; }
    if let Some((bytes, start)) = cur.internal_bytes_at(at) {
        let (mut p, end) = (at, (start + bytes.len()).min(high));
        while p < end && (bytes[p - start] & 0xC0) == 0x80 { p += 1; }
        return p;
    }
    let ch = text.char_of_byte(at);
    if text.byte_of_char(ch) == at { at } else { text.byte_of_char(ch + 1).min(high) }
}

/// A chunk's bytes and the window (START, END) of the text they are.
type Chunk<'a> = (&'a [u8], usize, usize);

/// A search over pieces of the text from `low`, and where the last one
/// starts.
pub(super) struct Asked {
    engine: regex::Search,
    low: usize,
    base: usize,
}

impl Asked {
    /// The groups of the last answer, in the text's positions.
    #[inline]
    pub(super) fn groups(&mut self) -> impl Iterator<Item = Option<(usize, usize)>> + '_ {
        let base = self.base;
        let shifted = move |(start, end)| (base + start, base + end);
        self.engine.groups().map(move |group| group.map(shifted))
    }
}

/// A search's pattern, what is known of the accessible text if it asks for
/// that, and what may stop it.
#[derive(Clone, Copy)]
pub(super) struct Query<'a> {
    pub(super) pat: &'a CompiledPattern,
    pub(super) facts: Option<&'a Facts<'a>>,
    pub(super) quit: Quit<'a>,
}

/// Bytes of the text from `start`. A match ends by `stop`, past which the
/// text goes on if there is `more`.
struct Piece<'t> {
    bytes: &'t [u8],
    start: usize,
    stop: usize,
    more: bool,
}

impl Query<'_> {
    /// What ASK finds in PIECE, both in the text's positions.
    #[inline]
    fn ask(&self, search: &mut Asked, piece: &Piece<'_>, point: usize, ask: impl FnOnce(&mut regex::Search, regex::Window<'_>) -> Answer) -> Answer {
        let &Piece { bytes, start, stop, more } = piece;
        search.base = start;
        // Point may lie before the accessible text, where no gap is.
        let (base, mark) = (start - search.low, point.wrapping_sub(search.low));
        match ask(&mut search.engine, regex::Window { text: bytes, stop: stop - start, more, base, facts: self.facts, mark, quit: self.quit }) {
            Ok(found) => Ok(found.map(|found| Found { start: start + found.start, end: start + found.end })),
            Err(Stop::More(at)) => Err(Stop::More(start + at)),
            Err(stop) => Err(stop),
        }
    }

    /// The match at AT.
    #[inline]
    fn match_at(&self, search: &mut Asked, piece: &Piece<'_>, point: usize, at: usize) -> Answer {
        self.ask(search, piece, point, |search, window| search.match_at(self.pat, window, at - piece.start))
    }

    /// The first match that starts from START to LAST.
    fn find(&self, search: &mut Asked, piece: &Piece<'_>, point: usize, start: usize, last: usize) -> Answer {
        self.ask(search, piece, point, |search, window| search.find(self.pat, window, start - piece.start, last - piece.start))
    }
}

/// What a search over one piece of the text comes to.
enum Step {
    Done(Option<Found>),
    /// No match starts before this position, or after it backward.
    On(usize),
}

/// The accessible text `low..high` of one buffer.
#[derive(Clone, Copy)]
struct Accessible<'a> {
    text: &'a Text,
    low: usize,
    high: usize,
    multibyte: bool,
    point: usize,
}

/// A search over it, a chunk at a time.
pub(super) struct ChunkSearch<'a> {
    of: Accessible<'a>,
    /// A copy of a window that no chunk holds.
    scratch: Vec<u8>,
    /// Its own: a borrowed one costs a load at each of a text's chunks.
    search: Asked,
}

impl<'a> Accessible<'a> {
    #[inline]
    fn new(buffer: TextRef<'a>) -> Self {
        let visible = buffer.accessible();
        Self {
            text: buffer.store_text(), low: visible.start.0, high: visible.end.0,
            multibyte: buffer.multibyte(), point: buffer.point().0,
        }
    }

    /// A new search over it.
    #[inline]
    fn search(&self) -> Asked {
        Asked { engine: regex::Search::default(), low: self.low, base: 0 }
    }

    fn floor(&self, cur: &mut Cursor<'a>, at: usize) -> usize {
        floor_boundary(self.text, cur, self.low, self.high, at)
    }

    fn ceil(&self, cur: &mut Cursor<'a>, at: usize) -> usize {
        ceil_boundary(self.text, cur, self.low, self.high, at)
    }

    #[inline]
    fn chunk(&self, cur: &mut Cursor<'a>, at: usize) -> Option<Chunk<'a>> {
        clipped_chunk(cur, self.low, self.high, at)
    }

    /// The bytes of RANGE, copied to SCRATCH unless one chunk has them.
    fn window<'b>(&self, scratch: &'b mut Vec<u8>, cur: &mut Cursor<'a>, range: Range<usize>) -> &'b [u8]
    where 'a: 'b {
        if range.is_empty() { return &[]; }
        if let Some((bytes, ws, we)) = self.chunk(cur, range.start) && range.start >= ws && range.end <= we {
            return &bytes[range.start - ws..range.end - ws];
        }
        scratch.clear();
        scratch.reserve(range.end - range.start);
        visit_internal(cur, range, self.multibyte, |b| { scratch.extend_from_slice(b); true });
        crate::text::count_copied(scratch.len());
        scratch
    }

    /// The piece around AT for matches that end by TARGET, or by LIMIT when
    /// the target is that far.
    fn piece<'b>(&self, scratch: &'b mut Vec<u8>, cur: &mut Cursor<'a>, at: usize, target: usize, limit: usize) -> Piece<'b>
    where 'a: 'b {
        let more = target < limit;
        let start = self.floor(cur, at.saturating_sub(SEARCH_MARGIN));
        let end = if more { target } else { self.ceil(cur, limit.saturating_add(SEARCH_MARGIN)) };
        Piece { bytes: self.window(scratch, cur, start..end), start, stop: target.min(limit), more }
    }

    /// The match at ORIGIN that ends by STOP, over longer and longer pieces.
    #[inline(never)]
    fn match_in_pieces(&self, cur: &mut Cursor<'a>, search: &mut Asked, q: Query<'_>, origin: usize, stop: usize) -> Answer {
        let mut scratch = Vec::new();
        let mut span = 32usize;
        loop {
            let target = self.ceil(cur, origin.saturating_add(span).min(stop));
            let piece = self.piece(&mut scratch, cur, origin, target, stop);
            match q.match_at(search, &piece, self.point, origin) {
                Err(Stop::More(_)) => span = span.saturating_mul(2),
                answer => return answer,
            }
        }
    }
}

/// Point, where a match may start, and the chunk it is in, if one holds it as
/// it lies.
pub(super) struct Here<'a> {
    of: Accessible<'a>,
    chunk: Option<Chunk<'a>>,
}

impl<'a> Here<'a> {
    /// Point in BUFFER, unless PATTERN cannot match there for the byte after it.
    #[inline]
    pub(super) fn new(buffer: TextRef<'a>, pattern: &CompiledPattern) -> Option<Self> {
        let of = Accessible::new(buffer);
        let chunk = if of.point < of.high { of.chunk(&mut of.text.cursor(), of.point) } else { None };
        let first = match chunk {
            Some((bytes, start, _)) => bytes.get(of.point - start).copied(),
            None => of.text.bytes(of.point..of.high.min(of.point + 1)).first().copied(),
        };
        (!pattern.rejects_first_byte(first)).then_some(Self { of, chunk })
    }

    /// A search to look with, which keeps the groups.
    #[inline]
    pub(super) fn search(&self) -> Asked {
        self.of.search()
    }

    /// The match there: most often the chunk tells.
    #[inline]
    pub(super) fn look(self, search: &mut Asked, q: Query<'_>) -> Answer {
        let Accessible { low, high, point, .. } = self.of;
        // The character before point is in it too, or there is none.
        if let Some((bytes, start, end)) = self.chunk && (point == low || point > start) {
            match q.match_at(search, &Piece { bytes, start, stop: end, more: end < high }, point, point) {
                Err(Stop::More(_)) => {}
                answer => return answer,
            }
        }
        self.of.match_in_pieces(&mut self.of.text.cursor(), search, q, point, high)
    }
}

impl<'a> ChunkSearch<'a> {
    #[inline]
    pub(super) fn new(buffer: TextRef<'a>) -> Self {
        let of = Accessible::new(buffer);
        Self { of, scratch: Vec::new(), search: of.search() }
    }

    /// The search, with the groups of the last match.
    pub(super) fn asked(self) -> Asked {
        self.search
    }

    /// The match at `origin` that ends by `stop`: in most texts one chunk
    /// tells.
    #[inline]
    fn match_at(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, origin: usize, stop: usize) -> Answer {
        let Accessible { low, high, point, .. } = self.of;
        if origin < stop
            && let Some((bytes, start, end)) = self.of.chunk(cur, origin)
            && (origin == low || origin > start)
        {
            let more = end < stop;
            if more || stop == high || stop + SEARCH_MARGIN <= end {
                let piece = Piece { bytes, start, stop: end.min(stop), more };
                match q.match_at(&mut self.search, &piece, point, origin) {
                    Err(Stop::More(_)) => {}
                    answer => return answer,
                }
            }
        }
        self.of.match_in_pieces(cur, &mut self.search, q, origin, stop)
    }

    /// Run COUNT searches, backward if it is negative, each a search of its
    /// own and all to LIMIT: where the last match leaves point. BEFORE gets
    /// the groups of the last match with one to follow it, which a failure
    /// leaves as the match data.
    #[inline]
    pub(super) fn run_repeat(&mut self, q: Query<'_>, count: i64, limit: usize, before: &mut Registers) -> Result<Option<usize>, Stop> {
        let mut cursor = self.of.text.cursor();
        // `\=` still tests the original point on each repetition.
        let mut point = self.of.point;
        let mut left = count.unsigned_abs();
        while left > 0 {
            let found = if count > 0 { self.search_forward(&mut cursor, q, point, limit) }
                else { self.search_backward(&mut cursor, q, point, limit) };
            #[cfg(test)]
            super::note(&super::WORK, usize::try_from(self.search.engine.work()).unwrap_or(usize::MAX));
            let Some(found) = found? else { return Ok(None) };
            point = if count > 0 { found.end } else { found.start };
            left -= 1;
            if left > 0 {
                before.clear();
                before.extend(self.search.groups());
                self.search.engine.renew();
            }
        }
        Ok(Some(point))
    }

    fn search_forward(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, origin: usize, limit: usize) -> Answer {
        let Accessible { low, high, point, .. } = self.of;
        let mut at = origin;
        while at < limit {
            let step = if let Some((bytes, start, end)) = self.of.chunk(cur, at) {
                if at == origin && (origin == low || origin > start) && limit <= end && (limit == high || limit + SEARCH_MARGIN <= end) {
                    let piece = Piece { bytes, start, stop: limit, more: false };
                    return q.find(&mut self.search, &piece, point, origin, limit);
                }
                self.step_fwd_chunk(cur, q, (bytes, start, end), at, limit)?
            } else {
                let reach = self.of.ceil(cur, at.saturating_add(32 * 1024).min(limit));
                let piece = self.of.piece(&mut self.scratch, cur, at, reach, limit);
                let (more, answer) = (piece.more, q.find(&mut self.search, &piece, point, at, reach));
                self.after_piece(cur, q, answer, (reach, more), limit)?
            };
            match step { Step::Done(found) => return Ok(found), Step::On(next) => at = next }
        }
        if at > limit { return Ok(None); }
        let piece = self.of.piece(&mut self.scratch, cur, at, at, at);
        q.find(&mut self.search, &piece, point, at, at)
    }

    fn step_fwd_chunk(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, (bytes, start, end): Chunk<'a>, at: usize, limit: usize) -> Result<Step, Stop> {
        let Accessible { low, high, point, .. } = self.of;
        // The character before AT is in another chunk.
        if at == start && at > low {
            if !q.pat.rejects_first_byte(bytes.first().copied())
                && let Some(found) = self.match_at(cur, q, at, limit)?
            {
                return Ok(Step::Done(Some(found)));
            }
            return Ok(Step::On(self.of.ceil(cur, at + 1)));
        }
        let reach = end.min(limit);
        let more = end < limit || (limit < high && limit + SEARCH_MARGIN > end);
        let answer = q.find(&mut self.search, &Piece { bytes, start, stop: reach, more }, point, at, reach);
        self.after_piece(cur, q, answer, (reach, more), limit)
    }

    /// Go on after ANSWER over a piece up to REACH, which has MORE after it.
    fn after_piece(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, answer: Answer, (reach, more): (usize, bool), limit: usize) -> Result<Step, Stop> {
        match answer {
            Ok(None) if more => Ok(Step::On(reach)),
            Err(Stop::More(from)) => self.longer(cur, q, from, reach, limit),
            answer => answer.map(Step::Done),
        }
    }

    /// Whether a match starts at FROM depends on text past REACH: ask over
    /// longer and longer pieces.
    fn longer(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, from: usize, reach: usize, limit: usize) -> Result<Step, Stop> {
        let mut span = reach.saturating_sub(from).max(64);
        loop {
            span = span.saturating_mul(2);
            let reach = self.of.ceil(cur, from.saturating_add(span).min(limit));
            let piece = self.of.piece(&mut self.scratch, cur, from, reach, limit);
            match q.find(&mut self.search, &piece, self.of.point, from, reach) {
                Ok(None) if piece.more => return Ok(Step::On(reach)),
                Err(Stop::More(at)) if at > from => return Ok(Step::On(at)),
                Err(Stop::More(_)) => {}
                answer => return answer.map(Step::Done),
            }
        }
    }

    fn search_backward(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, origin: usize, limit: usize) -> Answer {
        let Accessible { low, high, point, .. } = self.of;
        let limit = q.pat.backward_point_limit(origin, limit, point).map_or(limit, |at| self.of.floor(cur, at));
        if let Some((bytes, start, end)) = self.of.chunk(cur, low.max(origin.saturating_sub(1)))
            && limit >= start && (limit == low || limit > start) && origin <= end && (origin == high || origin + SEARCH_MARGIN <= end)
        {
            let piece = Piece { bytes, start, stop: origin, more: false };
            return q.find(&mut self.search, &piece, point, origin, limit);
        }
        let mut at = if origin > limit && q.pat.rejects_first_byte(None) { self.of.floor(cur, origin - 1) } else { origin };
        let mut hits = 0usize;
        loop {
            let Some(chunk) = self.of.chunk(cur, low.max(at.saturating_sub(1))) else {
                return self.search_backward_suffix(cur, q, at, (origin, limit));
            };
            match self.step_bwd_chunk(cur, q, chunk, at, (origin, limit), &mut hits)? {
                Step::Done(found) => return Ok(found),
                Step::On(next) => at = next,
            }
        }
    }

    fn step_bwd_chunk(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, (bytes, start, end): Chunk<'a>, at: usize, (origin, limit): (usize, usize), hits: &mut usize) -> Result<Step, Stop> {
        let Accessible { low, high, point, .. } = self.of;
        let lo = start.max(limit);
        // The character before the chunk is in another.
        let interior = if lo == start && lo > low { self.of.ceil(cur, start + 1) } else { lo };
        let whole = end >= origin && at == origin && (origin == high || origin + SEARCH_MARGIN <= end);
        let stop = end.min(origin);
        if at >= interior && at <= stop && stop > start {
            let piece = Piece { bytes: if whole { bytes } else { &bytes[..stop - start] }, start, stop, more: !whole };
            return match q.find(&mut self.search, &piece, point, at, interior) {
                Ok(None) if interior == lo || q.pat.rejects_first_byte(bytes.first().copied()) => Ok(self.before(cur, lo, limit)),
                Ok(None) => self.start_at(cur, q, lo, (origin, limit)),
                Err(Stop::More(from)) => {
                    *hits += 1;
                    if *hits > 2 { return self.search_backward_suffix(cur, q, from, (origin, limit)).map(Step::Done); }
                    self.start_at(cur, q, from, (origin, limit))
                }
                answer => answer.map(Step::Done),
            };
        }
        let first = (at < origin).then(|| self.of.text.bytes(at..at + 1).first().copied()).flatten();
        if q.pat.rejects_first_byte(first) { return Ok(self.before(cur, at, limit)); }
        self.start_at(cur, q, at, (origin, limit))
    }

    /// No match starts at AT: go on before it.
    fn before(&self, cur: &mut Cursor<'a>, at: usize, limit: usize) -> Step {
        if at <= limit { Step::Done(None) } else { Step::On(self.of.floor(cur, at - 1)) }
    }

    /// The match at AT, or go on before it.
    fn start_at(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, at: usize, (origin, limit): (usize, usize)) -> Result<Step, Stop> {
        Ok(match self.match_at(cur, q, at, origin)? {
            Some(found) => Step::Done(Some(found)),
            None => self.before(cur, at, limit),
        })
    }

    /// The first match back from AT, all the text up to ORIGIN in one piece.
    fn search_backward_suffix(&mut self, cur: &mut Cursor<'a>, q: Query<'_>, mut at: usize, (origin, limit): (usize, usize)) -> Answer {
        let mut span = origin.saturating_sub(at).max(64 * 1024);
        loop {
            let lo = self.of.floor(cur, at.saturating_sub(span).max(limit));
            let piece = self.of.piece(&mut self.scratch, cur, lo, origin, origin);
            let found = q.find(&mut self.search, &piece, self.of.point, at, lo)?;
            if found.is_some() || lo <= limit { return Ok(found); }
            at = self.of.floor(cur, lo - 1);
            span = span.saturating_mul(2);
        }
    }
}

/// Zero-copy `bidi::BidiText` adapter over a `romacs_store::Text`.
struct StoreBidiText<'a> {
    replacement: &'a dyn Fn(usize) -> Option<usize>,
    quit: &'a dyn Fn() -> bool,
    text: &'a Text,
    low: usize,
    high: usize,
    // CELL(Plain)
    cursor: RefCell<Cursor<'a>>,
}

impl ChunkSearch<'_> {
    /// Bidi probes use offsets relative to the accessible text. Keep a
    /// separate cursor for the reader while the matcher visits chunks.
    pub(super) fn with_bidi<T>(&mut self, queries: &[Query<'_>], replacement: &dyn Fn(usize) -> Option<usize>,
        body: impl FnOnce(&dyn bidi::BidiText, usize, &mut dyn FnMut(usize, usize) -> Option<usize>) -> T) -> T {
        let Accessible { text, low, high, point, .. } = self.of;
        self.of.point = point.clamp(low, high);
        let mut cursor = text.cursor();
        // A quit ends the walk: no later look matches either.
        let mut quit = false;
        let mut looks = |index: usize, at: usize| {
            if quit { return None; }
            self.search.engine.renew();
            let answer = self.match_at(&mut cursor, queries[index], low + at, high);
            quit = matches!(answer, Err(Stop::Quit));
            // As in GNU, a match given up is none.
            answer.ok().flatten().map(|found| found.end - (low + at))
        };
        let view = StoreBidiText { replacement, quit: queries[0].quit, text, low, high, cursor: RefCell::new(text.cursor()) };
        body(&view, point.clamp(low, high) - low, &mut looks)
    }
}

impl StoreBidiText<'_> {
    /// A place FOUND in the accessible text. Without one it was stopped, or
    /// else the text knows none.
    fn answer(&self, found: Option<usize>) -> Result<Option<usize>, bidi::Quit> {
        let Some(at) = found else { return bidi::BidiText::poll(self).map(|()| None) };
        Ok(Some(at - self.low))
    }
}

impl bidi::BidiText for StoreBidiText<'_> {
    fn len(&self) -> usize { self.high - self.low }
    fn byte_at(&self, at: usize) -> Option<u8> {
        let abs = self.low + at;
        if abs >= self.high { return None; }
        self.cursor.borrow_mut().internal_bytes_at(abs)
            .and_then(|(b, s)| b.get(abs - s).copied())
            .or_else(|| self.text.bytes(abs..abs + 1).first().copied())
    }
    fn floor_boundary(&self, at: usize) -> usize {
        floor_boundary(self.text, &mut self.cursor.borrow_mut(), self.low, self.high, self.low + at) - self.low
    }
    fn char_at(&self, pos: usize) -> Option<(char, usize)> {
        let abs = self.low + pos;
        if abs >= self.high { return None; }
        if let Some(end) = (self.replacement)(abs) && end > abs {
            return Some(('\u{fffc}', end.min(self.high) - abs));
        }
        self.cursor.borrow_mut().char_at(abs)
            .map(|(code, w)| (char::from_u32(code).unwrap_or('a'), w))
    }
    fn previous(&self, pos: usize) -> usize {
        if pos == 0 { 0 } else { self.cursor.borrow_mut().char_before(self.low + pos).map_or(0, |(_, w)| pos.saturating_sub(w)) }
    }
    fn line_start(&self, pos: usize) -> usize {
        self.cursor.borrow_mut().newline_before(self.low + pos, self.low).map_or(0, |nl| nl + 1 - self.low)
    }
    fn chars_in(&self, start: usize, end: usize) -> usize {
        if start >= end { 0 } else { self.text.char_of_byte(self.low + end) - self.text.char_of_byte(self.low + start) }
    }
    fn last_blank(&self, range: Range<usize>) -> Result<Option<usize>, bidi::Quit> {
        self.answer(self.text.last_blank(self.low + range.start..self.low + range.end, |_| !(self.quit)()))
    }
    fn last_letter(&self, at: usize) -> Result<Option<usize>, bidi::Quit> {
        self.answer(self.text.last_letter(self.low..self.low + at, |_| !(self.quit)()))
    }
    fn letterless(&self, at: usize, chars: usize) -> Result<usize, bidi::Quit> {
        let from = self.low + at;
        let to = self.text.byte_of_char(self.text.char_of_byte(from).saturating_add(chars));
        let end = self.text.letterless(from..to.min(self.high), |_| !(self.quit)());
        Ok(self.answer(end)?.unwrap_or(at))
    }
    fn poll(&self) -> Result<(), bidi::Quit> { if (self.quit)() { Err(bidi::Quit) } else { Ok(()) } }
}
