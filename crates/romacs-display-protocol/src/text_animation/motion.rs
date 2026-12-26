//! The motion of the kinds a GPU draws over a block as vectors and masks
//! (`TextAnimationKind::overlaid`): the Romacs mark, a rule's light sweep,
//! a flash and a beacon, and the wordmark of the landing, the overlay its
//! scene adds.  Each is a pure function of its seconds of motion,
//! so the render thread's clock alone moves it, a one-shot kind knows when
//! it has settled (and asks for no more frames), and the renderer draws
//! whatever a frame samples.
//!
//! Such a block is placed where its anchor's character is laid: the row
//! the host placed it on (`TextAnimation::placed`'s RISE) and the column of
//! the glyph showing its byte (`row_byte`).  Without a GPU it is not drawn:
//! the block shows the text Lisp laid out there, its still frame.

use super::{TextAnimation, TextAnimationKind};
use crate::display_rows::FrameRow;
use crate::face::FaceAttributes;
use crate::frame_glyphs::{FrameGlyph, FrameGlyphBuffer};
use crate::px;
use crate::types::{FaceId, Rect};
use std::f64::consts::TAU;
use std::time::Duration;

/// How the mark moves.
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum MarkStyle {
    /// A calm hold broken by crisp chromatic scanline bursts, the busy
    /// mark's timing (`crate::busy_logo`).
    Glitch,
    /// Breathing opacity with a slight shift toward the accent.
    Fade,
    /// Turning about its upright axis like a coin.
    Spin,
}

/// A one-shot rule sweep's length, and a looping one's cycle: its light
/// crosses the track again and again at one steady pace, with no rest.
pub const SWEEP: f64 = 0.65;
pub const LOOP_CYCLE: f64 = 1.3;
/// A flash's opacity at its start.
pub const FLASH_ALPHA: f32 = 0.30;
/// The beacon's breath, the mark's fade and spin periods, in seconds.
pub const BEACON_PERIOD: f64 = 2.2;
pub const MARK_PERIOD: f64 = 2.4;
/// The narrowest a spinning mark gets, as a share of its width: edge on
/// it still reads as a turned letter, never a one-pixel sliver.
pub const SPIN_FLOOR: f32 = 0.30;

/// T (0 to 1) eased in and out.
#[must_use]
pub fn ease_in_out(t: f64) -> f64 {
    let t = t.clamp(0.0, 1.0);
    if t < 0.5 { 4.0 * t * t * t } else { 1.0 - (-2.0 * t + 2.0).powi(3) / 2.0 }
}

/// A smooth 0 to 1 and back over PERIOD seconds, 0 at MOVED 0.
fn breath(moved: f64, period: f64) -> f32 {
    px::narrow(0.5 - 0.5 * (TAU * moved / period).cos())
}

/// How the mark shows after MOVED seconds of motion.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MarkSample {
    /// A glitch burst's seed, during a burst.
    pub glitch: Option<u64>,
    /// Its opacity.
    pub alpha: f32,
    /// How far its colour has moved toward the accent (0 to 1).
    pub tint: f32,
    /// Its width as a share of its full width (a spin's foreshortening).
    pub width: f32,
    /// A specular glint's strength (0 to 1): near face-on in a spin, and a
    /// fainter shimmer as it passes edge on.
    pub glint: f32,
}

impl MarkSample {
    /// The still mark.
    pub const STILL: Self = Self { glitch: None, alpha: 1.0, tint: 0.0, width: 1.0, glint: 0.0 };

    /// STYLE's mark after MOVED seconds.
    #[must_use]
    pub fn at(style: MarkStyle, moved: f64) -> Self {
        match style {
            MarkStyle::Glitch => {
                Self { glitch: crate::busy_logo::BusyLogoSample::at(seconds(moved)).glitch, ..Self::STILL }
            }
            MarkStyle::Fade => {
                let b = breath(moved, MARK_PERIOD);
                Self { alpha: 0.55 + 0.45 * (1.0 - b), tint: 0.35 * b, ..Self::STILL }
            }
            MarkStyle::Spin => {
                let face = px::narrow((TAU * moved / MARK_PERIOD).cos().abs());
                let edge = (1.0 - face).powi(6);
                Self { width: face.max(SPIN_FLOOR), alpha: 1.0 - 0.2 * edge, glint: 0.6 * face.powi(16) + 0.25 * edge, ..Self::STILL }
            }
        }
    }
}

fn seconds(moved: f64) -> Duration {
    Duration::from_secs_f64(moved.max(0.0))
}

/// Where a rule sweep's light is after MOVED seconds: its centre as a share
/// of the rule's length (it enters and leaves past either end), or None
/// once a one-shot sweep is over.  A one-shot sweep eases in and out; a
/// looping one moves at one pace, entering as it leaves, so it reads as
/// work going on.
#[must_use]
pub fn sweep_head(moved: f64, looping: bool) -> Option<f32> {
    if looping {
        return Some(px::narrow(-0.2 + 1.4 * moved.rem_euclid(LOOP_CYCLE) / LOOP_CYCLE));
    }
    (0.0..SWEEP).contains(&moved).then(|| px::narrow(-0.2 + 1.4 * ease_in_out(moved / SWEEP)))
}

/// A flash's opacity after MOVED seconds of its DURATION (milliseconds):
/// from `FLASH_ALPHA` easing out to nothing.
#[must_use]
pub fn flash_alpha(moved: f64, duration: u32) -> f32 {
    let d = f64::from(duration.max(1)) / 1000.0;
    let rest = 1.0 - (moved / d).clamp(0.0, 1.0);
    FLASH_ALPHA * px::narrow(rest * rest * rest)
}

/// How far below its place a letter of the landing's wordmark comes in, in
/// logical pixels.
pub const LETTER_RISE: f32 = 14.0;

/// How far each letter of the landing's wordmark has arrived MOVED seconds
/// into the landing, 0 to 1: its opacity, and the share of its rise it has
/// made.  All set out at once, each a little slower than the one before.
#[must_use]
pub fn letters(moved: f64) -> [f32; 6] {
    [1.87, 2.015, 2.16, 2.305, 2.45, 2.595].map(|length| px::narrow(late((moved / length).clamp(0.0, 1.0))))
}

/// U (0 to 1) held back to its last third: the cubic Bezier through
/// (0.96, 0) and (0.66, 0).
fn late(u: f64) -> f64 {
    if u >= 1.0 { return 1.0; }
    let (mut low, mut high) = (0.0, 1.0);
    for _ in 0..32 {
        let t: f64 = f64::midpoint(low, high);
        let x = 3.0 * (1.0 - t) * t * ((1.0 - t) * 0.96 + t * 0.66) + t.powi(3);
        if u < x { high = t } else { low = t }
    }
    low.powi(3)
}

/// The beacon's breath after MOVED seconds (0 to 1).
#[must_use]
pub fn beacon_pulse(moved: f64) -> f32 {
    breath(moved, BEACON_PERIOD)
}

impl TextAnimationKind {
    /// Whether a GPU draws it over its block as an overlay
    /// (`MotionOverlay`): a mark, a sweep, a flash or a beacon.
    #[must_use]
    pub fn overlaid(&self) -> bool {
        matches!(self, Self::Mark { .. } | Self::RuleSweep { .. } | Self::Flash { .. } | Self::Beacon { .. })
    }

    /// Whether its overlay covers its block's text, which is then taken out
    /// under it: all but a flash, which washes over the text.
    #[must_use]
    pub fn covers(&self) -> bool {
        self.overlaid() && !matches!(self, Self::Flash { .. })
    }

    /// The seconds after which it shows the same for good: the length of
    /// the landing, a one-shot sweep or a flash; None for one that goes on,
    /// as the loading screen's logo does while work is under way.
    #[must_use]
    pub fn settles_after(&self) -> Option<f64> {
        match *self {
            Self::Logo { .. } => Some(Duration::from_millis(romacs_logo::landing::MOTION_MS).as_secs_f64()),
            Self::RuleSweep { looping: false, .. } => Some(SWEEP),
            Self::Flash { duration_ms, .. } => Some(f64::from(duration_ms) / 1000.0),
            _ => None,
        }
    }

    /// How much longer it shows what it shows at MOVED, for a kind that holds
    /// still between changes (a glitching mark); None for any other.
    #[must_use]
    pub fn hold(&self, moved: f64) -> Option<Duration> {
        matches!(self, Self::Mark { style: MarkStyle::Glitch, .. })
            .then(|| crate::busy_logo::BusyLogoSample::at(seconds(moved)).next)
    }
}

/// One overlay a frame draws over its glyphs: ANIMATION's KIND in RECT
/// (frame pixels), cut to CLIP, MOVED seconds into its motion, or its still
/// form when STILL.  The logo's is its wordmark.
#[derive(Clone, Debug, PartialEq)]
pub struct MotionOverlay {
    pub kind: TextAnimationKind,
    pub rect: Rect,
    pub clip: Option<Rect>,
    /// How far down its first row a line struck through the text there is,
    /// for a kind drawn along that row.
    pub strike: f32,
    pub moved: f64,
    pub still: bool,
}

/// Where a frame lays a block: its rectangle, the clip of its anchor's
/// glyph and how far down its first row a line struck through it is.
pub type Block = (Rect, Option<Rect>, f32);

/// A character or stretch as a window's text row lays it.
struct Laid {
    x: f32,
    y: f32,
    width: f32,
    clip: Option<Rect>,
    /// The byte of the character it shows.
    byte: Option<u32>,
    stretch: bool,
    face: FaceId,
    ascent: f32,
}

/// What GLYPH lays in WINDOW's text; None for any other glyph.
fn laid(glyph: &FrameGlyph, window: u64) -> Option<Laid> {
    let (FrameGlyph::Char { slot_id, row_role, x, y, width, clip_rect, face_id, .. } | FrameGlyph::Shaped { slot_id, row_role, x, y, width, clip_rect, face_id, .. }
        | FrameGlyph::Stretch { slot_id, row_role, x, y, width, clip_rect, face_id, .. }) = glyph else { return None };
    if !row_role.is_text_row() || slot_id.window_id.get().cast_unsigned() != window { return None; }
    let (byte, ascent) = match glyph {
        FrameGlyph::Char { byte, ascent, .. } | FrameGlyph::Shaped { byte, ascent, .. } => (*byte, *ascent),
        _ => (None, 0.0),
    };
    Some(Laid { x: *x, y: *y, width: *width, clip: *clip_rect, byte, stretch: matches!(glyph, FrameGlyph::Stretch { .. }), face: *face_id, ascent })
}

impl TextAnimation {
    /// Its block in FRAME, placed where its anchor's character is laid
    /// (`row_byte` on the row its RISE names), as wide as its columns are
    /// laid out in its own window (`Self::laid_width`), with the clip of
    /// that character's glyph and how far down its row a line struck through
    /// it is; None where FRAME does not show it. Of FRAME's placed rows it reads its own alone.
    #[must_use]
    pub fn anchored_block(&self, frame: &FrameGlyphBuffer) -> Option<Block> {
        let (top, height) = self.rise?;
        let byte = self.row_byte?;
        // Past half a pixel, so the rows above and below, which end and
        // start where it does, are not read.
        let band = (top + 0.5, top + height.max(1.0) - 0.5);
        let row: Vec<Laid> = frame.rows.rows().filter(|row| row.may_show_text(self.window, band))
            .flat_map(FrameRow::glyph_refs).filter_map(|glyph| laid(&glyph, self.window)).collect();
        let anchor = row.iter().find(|glyph| glyph.byte == Some(byte) && glyph.y > top - 0.5 && glyph.y < top + height.max(1.0))?;
        let rect = Rect::new(anchor.x, top, self.laid_width(&row, anchor), height * px::of(self.rows.max(1)));
        // As the renderer strikes a stretch through: a third of its font's
        // ascent over the baseline.
        let ascent = frame.faces.get(&anchor.face).map_or(anchor.ascent, |face| px::signed(i64::from(face.font_ascent)));
        Some((rect, anchor.clip, anchor.y - top + ascent * 2.0 / 3.0))
    }

    /// The width its COLS columns take in ROW, its window's glyphs there,
    /// from ANCHOR: up to the right edge of its COLS-th column from it, each
    /// column past the row's last glyph one of ANCHOR's cells more.  A
    /// character is a column; a stretch (a tab, a space of a set width) as
    /// many as its width holds cells, so a block over a tab ends where its
    /// last character does.  A window's text scale, not the frame's first
    /// window, sizes its columns.
    fn laid_width(&self, row: &[Laid], anchor: &Laid) -> f32 {
        let (x, cell) = (anchor.x, anchor.width);
        let mut row: Vec<&Laid> = row.iter().filter(|glyph| (glyph.y - anchor.y).abs() < 0.5 && glyph.x >= x).collect();
        row.sort_by(|a, b| a.x.total_cmp(&b.x));
        let mut left = px::of(self.cols.max(1));
        let mut right = x;
        for glyph in row {
            if left <= 0.0 { break; }
            let columns = if glyph.stretch { (glyph.width / cell.max(1.0)).round().max(1.0) } else { 1.0 };
            right = if columns > left { glyph.x + left * cell } else { glyph.x + glyph.width };
            left -= columns;
        }
        right - x + cell * left.max(0.0)
    }

    /// Its overlay in the block a frame lays it in (`Self::anchored_block`)
    /// after MOVED seconds, still where STILL, for an overlaid kind.
    #[must_use]
    pub fn overlay(&self, (rect, clip, strike): Block, moved: f64, still: bool) -> MotionOverlay {
        MotionOverlay { kind: self.kind.clone(), rect, clip, strike, moved, still }
    }
}

/// Take WINDOW's text cells inside RECT out of FRAME for an overlay drawn
/// over them, as `super::clear` takes out a scene's block: a cell whose face
/// paints nothing past the frame's background goes, any other is blanked.
pub fn clear_within(frame: &mut FrameGlyphBuffer, window: u64, rect: Rect) {
    let inside = |glyph: &FrameGlyph| match glyph {
        FrameGlyph::Char { slot_id, row_role, x, y, width, height, .. } | FrameGlyph::Shaped { slot_id, row_role, x, y, width, height, .. } => {
            row_role.is_text_row() && slot_id.window_id.get().cast_unsigned() == window
                && x + width / 2.0 > rect.x && x + width / 2.0 < rect.right()
                && y + height / 2.0 > rect.y && y + height / 2.0 < rect.bottom()
        }
        _ => false,
    };
    let plain = plain_faces(frame);
    frame.retain_glyphs(|glyph| !(inside(glyph) && char_face(glyph).is_some_and(|id| plain.contains(&id))));
    frame.blank_glyphs(inside);
}

/// The faces of FRAME that paint nothing past its own background.
pub(super) fn plain_faces(frame: &FrameGlyphBuffer) -> std::collections::HashSet<FaceId> {
    let decorated = FaceAttributes::UNDERLINE | FaceAttributes::OVERLINE | FaceAttributes::STRIKE_THROUGH
        | FaceAttributes::INVERSE | FaceAttributes::BOX;
    let background = frame.background;
    frame.faces.iter()
        .filter(|(_, face)| face.background == background && !face.attributes.intersects(decorated))
        .map(|(id, _)| *id).collect()
}

fn char_face(glyph: &FrameGlyph) -> Option<FaceId> {
    match glyph {
        FrameGlyph::Char { face_id, .. } | FrameGlyph::Shaped { face_id, .. } => Some(*face_id),
        _ => None,
    }
}

#[cfg(test)]
#[path = "motion_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "anchor_tests.rs"]
mod anchor_tests;
