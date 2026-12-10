//! A frame's glyphs, shared by every copy of the frame until one of them
//! changes its glyphs: copying a frame copies two counts, and the copy that
//! edits its glyphs takes them for its own then (copy on write). A layout
//! engine keeps the frame it sends to the renderer, for a blink or a moved
//! cursor; neither copy pays for the thousands of glyphs it shares.
//!
//! The glyphs are the windows' and then the bars' (the tab bar and the
//! pane headers), each in its own share: a moved cursor paints the bars again and
//! leaves the windows' glyphs shared. Read, they are one sequence.
use super::FrameGlyph;
use std::sync::Arc;

/// The glyphs in order.
pub type Iter<'a> = std::iter::Chain<std::slice::Iter<'a, FrameGlyph>, std::slice::Iter<'a, FrameGlyph>>;
/// Some glyphs in order (`Glyphs::range`): the same two parts, cut.
pub type Range<'a> = Iter<'a>;

/// Room for a tab bar's and a few pane headers' glyphs, so painting them
/// grows no vector.
const BARS_ROOM: usize = 512;

/// How many glyphs of some draw media, whose pixels are not the glyphs'
/// own: images and shader surfaces.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct Media {
    images: usize,
    surfaces: usize,
}

impl Media {
    /// Exhaustive, so a new kind of glyph says whether it is media.
    #[inline]
    fn of(glyph: &FrameGlyph) -> Self {
        match glyph {
            FrameGlyph::Image { .. } => Self { images: 1, surfaces: 0 },
            FrameGlyph::Surface { .. } => Self { images: 0, surfaces: 1 },
            FrameGlyph::Char { .. }
            | FrameGlyph::Stretch { .. }
            | FrameGlyph::FringeBitmap { .. }
            | FrameGlyph::Background { .. }
            | FrameGlyph::Border { .. } => Self::default(),
        }
    }

    #[inline]
    fn add(&mut self, other: Self) {
        self.images += other.images;
        self.surfaces += other.surfaces;
    }

    fn sub(&mut self, other: Self) {
        self.images -= other.images;
        self.surfaces -= other.surfaces;
    }

    fn tally<'a>(glyphs: impl IntoIterator<Item = &'a FrameGlyph>) -> Self {
        let mut media = Self::default();
        glyphs.into_iter().for_each(|glyph| media.add(Self::of(glyph)));
        media
    }
}

/// The glyphs of a `FrameGlyphBuffer`, read as one sequence: the windows',
/// then the bars'. A mutable use copies the part it changes first, when
/// another frame shares it.
///
/// They count their media glyphs as they are added and taken, so a frame
/// of text answers [`Self::has_media`] without a look at its glyphs. A
/// glyph lent out mutable may change kind, so lending one forgets the
/// count, and the glyphs are looked through instead; [`Self::update`]
/// changes one and keeps it.
#[derive(Clone)]
pub struct Glyphs {
    body: Arc<Vec<FrameGlyph>>,
    bars: Arc<Vec<FrameGlyph>>,
    /// Whether a glyph added now is a bar's.
    at_bars: bool,
    /// The body's media glyphs, then the bars'; none while unknown.
    media: Option<[Media; 2]>,
}

impl Default for Glyphs {
    fn default() -> Self {
        Self { body: Arc::default(), bars: Arc::default(), at_bars: false, media: Some([Media::default(); 2]) }
    }
}

impl Glyphs {
    /// Whether these are OTHER's very glyphs, not a copy, the bars aside.
    #[must_use]
    pub fn shares(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.body, &other.body)
    }

    /// From here on, the glyphs added are the bars'.
    pub fn begin_bars(&mut self) {
        self.at_bars = true;
        if self.bars.is_empty() { Arc::make_mut(&mut self.bars).reserve(BARS_ROOM); }
    }

    /// The glyphs as they were before `begin_bars`: the bars' are gone and
    /// the windows' stay shared.
    pub fn drop_bars(&mut self) {
        (self.bars, self.at_bars) = (Arc::default(), false);
        if let Some(media) = &mut self.media { media[1] = Media::default(); }
    }

    /// The media glyphs: as counted, or looked for when the count is unknown.
    fn media(&self) -> Media {
        let Some([mut media, bars]) = self.media else { return Media::tally(self.iter()) };
        media.add(bars);
        debug_assert_eq!(media, Media::tally(self.iter()), "media glyphs miscounted");
        media
    }

    /// Change the glyph at INDEX with CHANGE, its kind too, keeping the
    /// media count: unknown while CHANGE runs, so a panic in it leaves the
    /// glyphs looked through instead.
    pub fn update(&mut self, index: usize, change: impl FnOnce(&mut FrameGlyph)) {
        let body = self.body.len();
        let (part, at) = if index < body { (0, index) } else { (1, index - body) };
        let counted = self.media.take();
        let Some(glyph) = Arc::make_mut(if part == 0 { &mut self.body } else { &mut self.bars }).get_mut(at) else {
            self.media = counted;
            return;
        };
        let was = Media::of(glyph);
        change(glyph);
        let is = Media::of(glyph);
        self.media = counted.map(|mut media| { media[part].sub(was); media[part].add(is); media });
    }

    /// Whether any glyph draws media: an image or a shader surface.
    #[must_use]
    pub fn has_media(&self) -> bool {
        self.media() != Media::default()
    }

    /// Whether any glyph is an image.
    #[must_use]
    pub fn has_images(&self) -> bool {
        self.media().images > 0
    }

    /// Whether any glyph is a shader surface.
    #[must_use]
    pub fn has_surfaces(&self) -> bool {
        self.media().surfaces > 0
    }

    /// The bars' glyphs alone.
    #[must_use]
    pub fn bars(&self) -> &[FrameGlyph] {
        &self.bars
    }

    #[inline]
    #[must_use]
    pub fn len(&self) -> usize {
        self.body.len() + self.bars.len()
    }

    #[inline]
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    #[inline]
    #[must_use]
    pub fn get(&self, index: usize) -> Option<&FrameGlyph> {
        self.body.get(index).or_else(|| self.bars.get(index - self.body.len()))
    }

    /// The glyphs RANGE covers.
    ///
    /// # Panics
    ///
    /// Past the end, as a slice's index.
    pub fn range(&self, range: std::ops::Range<usize>) -> Range<'_> {
        assert!(range.start <= range.end && range.end <= self.len(), "glyph range {range:?} past {}", self.len());
        let body = self.body.len();
        let cut = |at: usize| at.min(body);
        let bar = |at: usize| at.saturating_sub(body);
        self.body[cut(range.start)..cut(range.end)].iter().chain(self.bars[bar(range.start)..bar(range.end)].iter())
    }

    #[inline]
    pub fn get_mut(&mut self, index: usize) -> Option<&mut FrameGlyph> {
        self.media = None;
        let body = self.body.len();
        if index < body { Arc::make_mut(&mut self.body).get_mut(index) } else { Arc::make_mut(&mut self.bars).get_mut(index - body) }
    }

    #[inline]
    #[must_use]
    pub fn first(&self) -> Option<&FrameGlyph> {
        self.get(0)
    }

    #[inline]
    #[must_use]
    pub fn last(&self) -> Option<&FrameGlyph> {
        self.bars.last().or_else(|| self.body.last())
    }

    #[inline]
    pub fn iter(&self) -> Iter<'_> {
        self.body.iter().chain(self.bars.iter())
    }

    #[inline]
    pub fn iter_mut(&mut self) -> std::iter::Chain<std::slice::IterMut<'_, FrameGlyph>, std::slice::IterMut<'_, FrameGlyph>> {
        self.media = None;
        Arc::make_mut(&mut self.body).iter_mut().chain(Arc::make_mut(&mut self.bars).iter_mut())
    }

    #[expect(clippy::inline_always, reason = "the push's own part, inlined with it")]
    #[inline(always)]
    fn adding(&mut self) -> &mut Vec<FrameGlyph> {
        Arc::make_mut(if self.at_bars { &mut self.bars } else { &mut self.body })
    }

    /// Room for ADDITIONAL more glyphs where they are added now.
    pub fn reserve(&mut self, additional: usize) {
        self.adding().reserve(additional);
    }

    /// The last glyph.
    #[inline]
    pub fn last_mut(&mut self) -> Option<&mut FrameGlyph> {
        self.media = None;
        if self.bars.is_empty() { Arc::make_mut(&mut self.body).last_mut() } else { Arc::make_mut(&mut self.bars).last_mut() }
    }

    /// Take the glyph at INDEX out.
    ///
    /// # Panics
    ///
    /// Past the end, as a vector's `remove`.
    pub fn remove(&mut self, index: usize) -> FrameGlyph {
        let body = self.body.len();
        let (part, at) = if index < body { (0, index) } else { (1, index - body) };
        let glyph = Arc::make_mut(if part == 0 { &mut self.body } else { &mut self.bars }).remove(at);
        if let Some(media) = &mut self.media { media[part].sub(Media::of(&glyph)); }
        glyph
    }

    #[expect(clippy::inline_always, reason = "a layout pushes thousands of glyphs a frame: each is built in place only where the push is inlined into its builder")]
    #[inline(always)]
    pub fn push(&mut self, glyph: FrameGlyph) {
        let added = Media::of(&glyph);
        self.adding().push(glyph);
        if let Some(media) = &mut self.media { media[usize::from(self.at_bars)].add(added); }
    }

    pub fn retain(&mut self, mut keep: impl FnMut(&FrameGlyph) -> bool) {
        self.media = None;
        Arc::make_mut(&mut self.body).retain(&mut keep);
        Arc::make_mut(&mut self.bars).retain(keep);
        self.recount();
    }

    /// Count the media glyphs anew.
    fn recount(&mut self) {
        self.media = Some([Media::tally(self.body.iter()), Media::tally(self.bars.iter())]);
    }

    pub fn clear(&mut self) {
        *self = Self::default();
    }

    /// The glyphs as one vector.
    #[must_use]
    pub fn to_vec(&self) -> Vec<FrameGlyph> {
        self.iter().cloned().collect()
    }

    /// The glyphs as one vector, taken without a copy where none shares them.
    #[must_use]
    pub fn into_vec(self) -> Vec<FrameGlyph> {
        let mut body = Arc::unwrap_or_clone(self.body);
        body.extend(Arc::unwrap_or_clone(self.bars));
        body
    }
}

impl std::fmt::Debug for Glyphs {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(self.iter()).finish()
    }
}

impl std::ops::Index<usize> for Glyphs {
    type Output = FrameGlyph;
    #[inline]
    fn index(&self, index: usize) -> &FrameGlyph {
        let body = self.body.len();
        if index < body { &self.body[index] } else { &self.bars[index - body] }
    }
}

impl std::ops::IndexMut<usize> for Glyphs {
    #[inline]
    fn index_mut(&mut self, index: usize) -> &mut FrameGlyph {
        self.media = None;
        let body = self.body.len();
        if index < body { &mut Arc::make_mut(&mut self.body)[index] } else { &mut Arc::make_mut(&mut self.bars)[index - body] }
    }
}

impl Extend<FrameGlyph> for Glyphs {
    fn extend<I: IntoIterator<Item = FrameGlyph>>(&mut self, glyphs: I) {
        self.media = None;
        self.adding().extend(glyphs);
        self.recount();
    }
}

impl PartialEq for Glyphs {
    fn eq(&self, other: &Self) -> bool {
        (self.shares(other) && Arc::ptr_eq(&self.bars, &other.bars))
            || (self.len() == other.len() && self.iter().eq(other.iter()))
    }
}

impl From<Vec<FrameGlyph>> for Glyphs {
    fn from(glyphs: Vec<FrameGlyph>) -> Self {
        let media = Some([Media::tally(&glyphs), Media::default()]);
        Self { body: Arc::new(glyphs), media, ..Self::default() }
    }
}

impl<'a> IntoIterator for &'a Glyphs {
    type Item = &'a FrameGlyph;
    type IntoIter = Iter<'a>;
    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}

impl<'a> IntoIterator for &'a mut Glyphs {
    type Item = &'a mut FrameGlyph;
    type IntoIter = std::iter::Chain<std::slice::IterMut<'a, FrameGlyph>, std::slice::IterMut<'a, FrameGlyph>>;
    fn into_iter(self) -> Self::IntoIter {
        self.iter_mut()
    }
}

impl PartialEq<Glyphs> for Vec<FrameGlyph> {
    fn eq(&self, other: &Glyphs) -> bool {
        self.len() == other.len() && self.iter().eq(other.iter())
    }
}
