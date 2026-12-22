//! The text animations a window draws over its evaluator frame
//! (`romacs_display_protocol::text_animation`): their clock, their motion
//! time and the cells of the frame they reached.  Nothing here runs Lisp
//! or waits for the evaluator; a tick only asks for a redraw, and every
//! draw paints the cells over its copy of the current frame.
//!
//! An animation moves only while Lisp says it may (`moving`) and the
//! window has focus and is not occluded.  Motion stops at once, and starts
//! again with a still first frame: a pause, a hidden workspace or a lost
//! focus costs nothing and is never caught up.
//!
//! Where the renderer allows dynamic effects (a GPU), an animation is drawn
//! as a page scene (`page_scenes.rs`) over its blanked cells, at the display's
//! rate; elsewhere, and if the GPU refuses the scene, as its cells.  An
//! overlaid kind (a mark, a sweep, a flash, a beacon) is drawn by the GPU
//! over the frame that shows its window, the root frame or a child frame
//! (`MotionOverlay`), and elsewhere not at all: its text shows.  A one-shot
//! kind that has settled, the landing among them, asks for no more frames;
//! the landing's mark moves again only while it turns to the pointer.
//! Under `ROMACS_DIAGNOSTICS=1` each change of how an animation is drawn
//! (scene and where, cells, or out of view) is a line on stderr.
use super::frame_stats::write_message;
use romacs_display_protocol::display_rows::{FrameRow, RowKind};
use romacs_display_protocol::face::FaceAttributes;
use romacs_display_protocol::{FaceId, FrameGlyph, FrameGlyphBuffer, Rect};
use romacs_display_protocol::types::Point;
use romacs_display_protocol::text_animation::{MarkStyle, MotionOverlay, TextAnimation, TextAnimationKind, clear, paint};
use romacs_renderer_wgpu::{WgpuGlyphAtlas, WgpuRenderer};
use rustc_hash::FxHashSet;
use std::collections::BTreeMap;
use std::num::NonZeroU16;
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::frame_sched::{frame_interval, phase_delay};
use super::page_scenes::{self, PageScene};

/// Most motion one frame advances, however late it is.
const MAX_STEP: Duration = Duration::from_millis(80);

/// Actual samples advance motion. Late wakes must not move the display phase.
#[derive(Clone, Copy)]
struct MotionFrame {
    at: Instant,
    phase: Instant,
}

struct Running {
    animation: TextAnimation,
    /// Seconds of motion so far.
    moved: f64,
    /// None after a stop.
    last: Option<MotionFrame>,
    /// The cells for `moved`, computed once per frame reached.
    cells: Option<(f64, Vec<romacs_logo::Cell>)>,
    /// The scene drawing it on the GPU.
    scene: Option<PageScene>,
    /// How the last painted frame drew it.
    drawn: Option<Drawn>,
    /// The root missed this overlay and no live child has reported it yet.
    awaiting_child: bool,
}

/// How a frame draws an animation.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Drawn {
    /// As its scene's placement, at this frame rectangle.
    Scene(kurbo::Rect),
    /// As an overlay over this frame rectangle.
    Overlay(kurbo::Rect),
    /// As its cells.
    Cells,
    /// Not at all: its block is out of its window's view.
    Hidden,
}

impl Running {
    fn drawn_as_scene(&self) -> bool {
        self.scene.as_ref().is_some_and(|s| s.shown.is_some() && !s.failed)
    }

    fn gpu(&self) -> bool {
        self.drawn_as_scene() || self.animation.kind.overlaid()
    }

    /// Whether it moves by itself, or turns to POINTER.
    fn runs(&self, halted: bool, pointer: Option<Point>) -> bool {
        self.animation.moving && !halted
            && (self.animation.kind.settles_after().is_none_or(|end| self.moved < end)
                || self.drawn_as_scene() && self.scene.as_ref().is_some_and(|scene| scene.leans(pointer)))
    }

    fn deadline(&self, now: Instant, rate: Option<NonZeroU16>) -> Option<Instant> {
        let display = rate.filter(|_| self.gpu());
        let fps = display.map_or(self.animation.fps, |hz| u32::from(hz.get()));
        if fps == 0 { return None; }
        let Some(last) = self.last else { return Some(now) };
        // Glitch has its own burst boundaries. Even a wait exactly one
        // frame long starts at the end of its hold, not the display phase.
        let delay = match (&self.animation.kind, display) {
            (TextAnimationKind::Mark { style: MarkStyle::Glitch, .. }, _) | (_, None) =>
                Duration::from_secs_f64(self.animation.kind.next_frame(self.moved, fps)?),
            (_, Some(hz)) => phase_delay(last.at - last.phase, frame_interval(hz)),
        };
        Some(last.at + delay)
    }

    fn advance(&mut self, now: Instant, due: Instant) {
        let phase = if let Some(last) = self.last {
            // A wait it asked for is motion, not lateness.
            let step = (now - last.at).min(MAX_STEP.max(due - last.at));
            self.moved += step.as_secs_f64();
            last.phase
        } else {
            // The first frame after a stop is the one it stopped at.
            now
        };
        self.last = Some(MotionFrame { at: now, phase });
    }

    /// Whether the last painted frame drew it so a tick shows: not out of
    /// view, nor an overlaid kind left to its text.  Before any frame was
    /// painted, it may.
    fn drawable(&self) -> bool {
        match self.drawn {
            Some(Drawn::Hidden) => false,
            Some(Drawn::Cells) => self.animation.fps != 0 && !self.animation.kind.overlaid(),
            _ => true,
        }
    }

    /// Whether it moves now: it runs (`Self::runs`) and is drawn.  One out
    /// of view asks for no frames until a frame shows it again.
    fn moves(&self, halted: bool, pointer: Option<Point>) -> bool {
        self.drawable() && self.runs(halted, pointer)
    }
}

#[derive(Default)]
pub(crate) struct TextAnimations {
    running: BTreeMap<u64, Running>,
    unfocused: bool,
    occluded: bool,
    /// Where the pointer is in the window, while it is inside.
    pointer: Option<Point>,
    /// Whether the renderer draws motion (a GPU), as the last scenes
    /// prepared said: else an overlaid kind is not drawn.
    dynamic: bool,
}

impl TextAnimations {
    /// Release retired scenes immediately: a hidden or closing window may
    /// never prepare another frame. Device loss drops the entire renderer.
    pub(super) fn install(&mut self, animations: Vec<(u64, TextAnimation)>, renderer: Option<&mut WgpuRenderer>) {
        let retired = self.replace(animations);
        if let Some(renderer) = renderer {
            for scene in retired { scene.free(renderer); }
        }
    }

    /// The animations a new frame names, by key: these and no others.
    /// One that continues its motion keeps its motion time; one under the
    /// same key keeps its scene, which starts its motion over by itself.
    pub(crate) fn replace(&mut self, animations: Vec<(u64, TextAnimation)>) -> Vec<PageScene> {
        let mut retired = Vec::new();
        let mut previous = std::mem::take(&mut self.running);
        for (id, animation) in animations {
            let (mut scene, drawn, before) = match previous.remove(&id) {
                Some(mut r) => (r.scene.take(), r.drawn, Some(r).filter(|r| r.animation.continues(&animation))),
                None => (None, None, None),
            };
            if !animation.kind.scened() && let Some(scene) = scene.take() {
                retired.push(scene);
            }
            let moved = before.as_ref().map_or(0.0, |r| r.moved);
            let last = before.as_ref().and_then(|r| r.last).filter(|_| animation.moving);
            let cells = before.filter(|r| r.animation == animation).and_then(|r| r.cells);
            self.running.insert(id, Running { animation, moved, last, cells, scene, drawn, awaiting_child: false });
        }
        retired.extend(previous.into_values().filter_map(|r| r.scene));
        retired
    }

    /// Bring the scene of every animation to its motion time in FRAME, where
    /// GPU allows it; the others are drawn as cells.
    pub(crate) fn prepare_scenes(&mut self, frame: &FrameGlyphBuffer, gpu: bool,
                                 pointer: Option<Point>, scale: f32, renderer: &mut WgpuRenderer) {
        self.dynamic = gpu;
        self.pointer = pointer;
        for running in self.running.values_mut() {
            if !gpu || !running.animation.kind.scened() {
                if let Some(scene) = running.scene.take() { scene.free(renderer); }
                continue;
            }
            let scene = running.scene.get_or_insert_with(PageScene::new);
            if !scene.failed { scene.prepare(frame, &running.animation, running.moved, pointer, scale, renderer); }
        }
    }

    /// Draw the scenes [`Self::prepare_scenes`] left to draw.
    pub(crate) fn draw_scenes(&mut self, renderer: &mut WgpuRenderer, atlas: &mut WgpuGlyphAtlas) {
        for scene in self.running.values_mut().filter_map(|r| r.scene.as_mut()) {
            if !scene.failed { scene.draw(renderer, atlas); }
        }
    }

    pub(crate) fn focus(&mut self, focused: bool) { self.halt_if(!focused, |s| &mut s.unfocused); }

    pub(crate) fn occlude(&mut self, occluded: bool) { self.halt_if(occluded, |s| &mut s.occluded); }

    fn halt_if(&mut self, halted: bool, flag: impl Fn(&mut Self) -> &mut bool) {
        *flag(self) = halted;
        if halted { for running in self.running.values_mut() { running.last = None; } }
    }

    /// The pointer's place in the window, none outside it.
    pub(super) fn point(&mut self, pointer: Option<Point>) { self.pointer = pointer; }

    fn halted(&self) -> bool { self.unfocused || self.occluded }

    fn needs_display_rate(&self) -> bool {
        self.running.values().any(|r| r.gpu() && r.moves(self.halted(), self.pointer))
    }

    fn deadline(&self, now: Instant, rate: Option<NonZeroU16>) -> Option<Instant> {
        self.running.values().filter(|r| r.moves(self.halted(), self.pointer))
            .filter_map(|r| r.deadline(now, rate)).min()
    }

    /// Advance every animation whose frame is due at NOW.
    pub(crate) fn tick(&mut self, now: Instant, rate: Option<NonZeroU16>) -> bool {
        let mut advanced = false;
        let (halted, pointer) = (self.halted(), self.pointer);
        for running in self.running.values_mut().filter(|r| r.moves(halted, pointer)) {
            if let Some(due) = running.deadline(now, rate).filter(|&due| due <= now) {
                running.advance(now, due);
                advanced = true;
            }
        }
        advanced
    }

    /// Look up the frame's windows only when an overlay needs them.
    fn overlay_windows(&self, frame: &FrameGlyphBuffer) -> Option<FxHashSet<u64>> {
        self.running.values().any(|r| r.animation.kind.overlaid()).then(|| visible_windows(frame))
    }

    /// Keep the root shared until a cell, scene or visible overlay writes it.
    /// Later animations see earlier ones' edits, in animation key order.
    pub(crate) fn paint(&mut self, frame: &mut Arc<FrameGlyphBuffer>) {
        if self.running.is_empty() { return; }
        let windows = self.overlay_windows(frame).unwrap_or_default();
        let halted = self.halted();
        for running in self.running.values_mut() {
            let window = running.animation.window;
            if running.animation.kind.overlaid() {
                if !windows.contains(&window) {
                    running.awaiting_child = true;
                    continue;
                }
                if let Some(overlay) = running.overlay(frame, self.dynamic, halted) {
                    apply_overlay(Arc::make_mut(frame), window, overlay);
                }
            } else {
                let frame = Arc::make_mut(frame);
                running.paint_cells(frame);
                frame.layout_identity = 0;
            }
        }
    }

    /// CHILD with its overlays, or None to draw it unchanged. Scenes and
    /// cells stay the root frame's.
    pub(crate) fn painted_child(&mut self, child: &FrameGlyphBuffer) -> Option<FrameGlyphBuffer> {
        let windows = self.overlay_windows(child)?;
        let halted = self.halted();
        let mut painted = None;
        for running in self.running.values_mut() {
            let window = running.animation.window;
            if running.animation.kind.overlaid() && windows.contains(&window)
                && let Some(overlay) = running.overlay(painted.as_ref().unwrap_or(child), self.dynamic, halted)
            {
                apply_overlay(painted.get_or_insert_with(|| child.clone()), window, overlay);
            }
        }
        painted
    }

    /// Only after the live children paint do we know which overlays
    /// had no visible window, including panes clipped down to no text.
    pub(super) fn finish_paint(&mut self) {
        for running in self.running.values_mut().filter(|r| r.awaiting_child) {
            running.report(Drawn::Hidden);
        }
    }

    #[cfg(test)]
    pub(crate) fn is_empty(&self) -> bool { self.running.is_empty() }

    /// How the last painted frame drew animation ID.
    #[cfg(test)]
    pub(crate) fn drawn(&self, id: u64) -> Option<Drawn> { self.running.get(&id).and_then(|r| r.drawn) }
}

impl Running {
    /// Paint a scene's surface or its cells over FRAME.
    fn paint_cells(&mut self, frame: &mut FrameGlyphBuffer) {
        // A thread's block, confirmed on this frame's rows.
        let Some(placed) = romacs_display_protocol::text_animation::located(frame, &self.animation) else {
            self.report(Drawn::Hidden);
            return;
        };
        let block = page_scenes::block(frame, &placed);
        let shown = self.scene.as_ref().filter(|_| self.drawn_as_scene())
            .zip(block)
            .and_then(|(scene, block)| scene.glyph(&block));
        self.report(match (&shown, block) {
            (Some(FrameGlyph::Surface { x, y, width, height, .. }), _) =>
                Drawn::Scene(kurbo::Rect::new(f64::from(*x), f64::from(*y), f64::from(x + width), f64::from(y + height))),
            (_, Some(_)) => Drawn::Cells,
            (_, None) => Drawn::Hidden,
        });
        if let Some(glyph) = shown {
            // The scene covers the block: its cells are taken out, not
            // blanked, so a tick draws the scene and the rest alone.
            clear(frame, &self.animation);
            frame.rows.push(glyph);
            return;
        }
        let moved = self.moved;
        if self.cells.as_ref().map(|(at, _)| *at) != Some(moved) {
            self.cells = Some((moved, self.animation.cells(moved)));
        }
        if let Some((_, cells)) = &self.cells { paint(frame, &placed, cells); }
    }

    /// Report visibility even when the frame needs no write.
    fn overlay(&mut self, frame: &FrameGlyphBuffer, dynamic: bool, halted: bool) -> Option<MotionOverlay> {
        let animation = &self.animation;
        let settled = animation.kind.settles_after().is_some_and(|end| self.moved >= end);
        if !dynamic || (settled && !animation.kind.covers()) {
            self.report(Drawn::Cells);
            return None;
        }
        let still = animation.still || !self.runs(halted, None);
        let Some(overlay) = animation.overlay(frame, self.moved, still) else {
            self.report(Drawn::Hidden);
            return None;
        };
        let r = overlay.rect;
        self.report(Drawn::Overlay(kurbo::Rect::new(f64::from(r.x), f64::from(r.y), f64::from(r.right()), f64::from(r.bottom()))));
        Some(overlay)
    }

    /// Keep how this frame draws it; say so when that changed.  Once it is
    /// no longer drawn its clock stops: it keeps its motion and starts
    /// again with a still first frame when a frame shows it again.
    fn report(&mut self, drawn: Drawn) {
        self.awaiting_child = false;
        if self.drawn == Some(drawn) { return; }
        self.drawn = Some(drawn);
        if !self.drawable() { self.last = None; }
        if !super::diagnostics() { return; }
        let window = self.animation.window;
        match drawn {
            Drawn::Scene(r) | Drawn::Overlay(r) => write_message(format_args!(
                "romacs-text-animation: window={window} drawn={} x={} y={} width={} height={}",
                if matches!(drawn, Drawn::Scene(_)) { "scene" } else { "overlay" }, r.x0, r.y0, r.width(), r.height())),
            Drawn::Cells => write_message(format_args!("romacs-text-animation: window={window} drawn=cells")),
            Drawn::Hidden => write_message(format_args!("romacs-text-animation: window={window} drawn=hidden")),
        }
    }
}

/// A flash washes over the glyph pass, so its retained picture stays valid.
/// Covering overlays remove text and must invalidate it.
fn apply_overlay(frame: &mut FrameGlyphBuffer, window: u64, overlay: MotionOverlay) {
    if overlay.kind.covers() {
        clear_within_pruned(frame, window, overlay.rect);
        frame.layout_identity = 0;
    }
    frame.motion_overlays.push(overlay);
}

/// Windows whose text rows show at least one character in FRAME, without
/// unpacking `PlacedRow` glyphs.
fn visible_windows(frame: &FrameGlyphBuffer) -> FxHashSet<u64> {
    #[cfg(test)]
    romacs_display_protocol::call_count::count("animation.visible-windows");
    let mut windows = FxHashSet::default();
    for row in frame.rows.rows() {
        match row {
            FrameRow::Placed(placed) if placed.role.is_text_row() => {
                let id = placed.window.get().cast_unsigned();
                if !windows.contains(&id)
                    && placed.row.glyphs.iter().any(|g| matches!(g.kind, RowKind::Char | RowKind::Composed))
                {
                    windows.insert(id);
                }
            }
            FrameRow::Loose { glyphs, .. } => {
                for glyph in glyphs.iter() {
                    if let FrameGlyph::Char { slot_id, row_role, .. } = glyph && row_role.is_text_row() {
                        windows.insert(slot_id.window_id.get().cast_unsigned());
                    }
                }
            }
            FrameRow::Placed(_) => {}
        }
    }
    windows
}

/// Whether ROW may contain a text character of WINDOW whose vertical centre
/// lies strictly inside RECT.
fn row_intersects_rect(row: &FrameRow, window: u64, rect: Rect) -> bool {
    let FrameRow::Placed(placed) = row else { return true };
    placed.role.is_text_row()
        && placed.window.get().cast_unsigned() == window
        && placed.origin.1 + placed.row.extent.1 > rect.y
        && placed.origin.1 + placed.row.extent.0 < rect.bottom()
}

/// Take WINDOW's text cells inside RECT out of FRAME, pruning to rows whose
/// window and Y-extent intersect RECT without unpacking non-overlapping rows.
fn clear_within_pruned(frame: &mut FrameGlyphBuffer, window: u64, rect: Rect) {
    if !frame.rows.rows().any(|row| row_intersects_rect(row, window, rect)) {
        return;
    }
    let decorated = FaceAttributes::UNDERLINE | FaceAttributes::OVERLINE | FaceAttributes::STRIKE_THROUGH
        | FaceAttributes::INVERSE | FaceAttributes::BOX;
    let background = frame.background;
    let plain: FxHashSet<FaceId> = frame.faces.iter()
        .filter(|(_, face)| face.background == background && !face.attributes.intersects(decorated))
        .map(|(id, _)| *id)
        .collect();
    let inside = |glyph: &FrameGlyph| match glyph {
        FrameGlyph::Char { slot_id, row_role, x, y, width, height, .. } => {
            row_role.is_text_row() && slot_id.window_id.get().cast_unsigned() == window
                && x + width / 2.0 > rect.x && x + width / 2.0 < rect.right()
                && y + height / 2.0 > rect.y && y + height / 2.0 < rect.bottom()
        }
        _ => false,
    };
    frame.rows.retain_rows(
        |row| row_intersects_rect(row, window, rect),
        |glyph| !(inside(glyph) && matches!(glyph, FrameGlyph::Char { face_id, .. } if plain.contains(face_id))),
    );
    frame.rows.update_rows(
        |row| row_intersects_rect(row, window, rect),
        |_, glyph| if inside(glyph) && let FrameGlyph::Char { char, .. } = glyph { *char = ' '; },
    );
}

impl super::state::RenderApp {
    /// Each root owns the motion of its scene and its children's overlays.
    pub(super) fn service_text_animations(&mut self, now: Instant) -> Option<Instant> {
        self.frame_windows.windows.values_mut()
            .filter(|window| window.window().is_some() && window.render.present_mapping().is_some())
            .filter_map(|window| service_window(window, now, Self::window_max_rate))
            .min()
    }
}

fn service_window(
    window: &mut super::frame_windows::GuiFrameWindowState,
    now: Instant,
    rate: impl FnOnce(&super::frame_windows::GuiFrameWindowState) -> NonZeroU16,
) -> Option<Instant> {
    let pointer = window.render.pointer();
    window.render.compositor.text_animations.point(pointer);
    let rate = window.render.compositor.text_animations.needs_display_rate().then(|| rate(window));
    let animations = &mut window.render.compositor.text_animations;
    let advanced = animations.tick(now, rate);
    let due = animations.deadline(now, rate);
    if advanced { redraw(window); }
    due
}

/// Redraw WINDOW whole: its scene changed with no new frame.
fn redraw(window: &mut super::frame_windows::GuiFrameWindowState) {
    let compositor = &mut window.render.compositor;
    compositor.current_scene_generation = super::frame_state::next_scene_generation();
    window.render.mark_dirty();
    window.request_redraw();
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod pruning_tests {
    use super::*;
    use romacs_display_protocol::display_rows::{DisplayRow, Look, PlacedRow, RowGlyph, RowInk};
    use romacs_display_protocol::face::{BoxVerticalEdges, Face};
    use romacs_display_protocol::frame_glyphs::GlyphRowRole;
    use romacs_display_protocol::text_animation::{MarkStyle, TextAnimationKind, clear_within};
    use romacs_display_protocol::types::{Color, DisplayWindowId};
    use std::sync::Arc;

    #[test]
    fn visible_windows_and_clear_within_pruned_match_reference_and_preserve_untouched_rows() {
        let mut frame = FrameGlyphBuffer::new();
        frame.char_width = 8.0;
        frame.background = Color::BLACK;
        let mut f = Face::new(FaceId::new(1));
        f.background = Color::BLACK;
        frame.faces.insert(f.id, f);
        for r in 0..30u16 {
            let glyphs: Vec<RowGlyph> = (0u16..).zip("ab R cd".chars()).map(|(c, ch)| RowGlyph {
                x: f32::from(c) * 8.0, y: 0.0, dy: 0.0, width: 8.0, height: 16.0, ascent: 12.0,
                ch: ch as u32, byte: u32::from(c), slot: 0, kind: RowKind::Char,
                look: Look::new(BoxVerticalEdges::Both, RowInk::Face),
            }).collect();
            frame.rows.place(PlacedRow {
                origin: (0.0, f32::from(r) * 16.0), window: DisplayWindowId::new(1),
                role: GlyphRowRole::Text, clip: None, ink_clip: None, cell: (8.0, 16.0),
                palette: Arc::from([FaceId::new(1); 3]),
                row: Arc::new(DisplayRow::new(glyphs, vec![]).lasting()),
            });
        }
        assert!(visible_windows(&frame).contains(&1));
        assert!(!visible_windows(&frame).contains(&2));
        let mut expected = frame.clone();
        let rect = Rect::new(24.0, 160.0, 16.0, 16.0);
        clear_within(&mut expected, 1, rect);
        let mut actual = frame.clone();
        clear_within_pruned(&mut actual, 1, rect);
        assert_eq!(actual.glyphs().collect::<Vec<_>>(), expected.glyphs().collect::<Vec<_>>());
        let placed = actual.rows.rows().filter(|r| matches!(r, FrameRow::Placed(_))).count();
        assert_eq!(placed, 29, "only the 1 overlapping row should be unpacked");
        let mut anims = TextAnimations { dynamic: true, ..Default::default() };
        let mark = TextAnimationKind::Mark { style: MarkStyle::Fade, epoch: 1, colour: [255; 3], accent: [0; 3] };
        anims.replace(vec![(1, TextAnimation {
            window: 1, top: 10, cols: 2, rows: 1, anchor: Some(3), rise: Some((160.0, 16.0)),
            row_byte: Some(3), fps: 30, moving: true, still: false, kind: mark,
        })]);
        let mut frame = Arc::new(frame);
        anims.paint(&mut frame);
        assert_eq!(frame.motion_overlays.len(), 1);
        assert_eq!(frame.rows.rows().filter(|r| matches!(r, FrameRow::Placed(_))).count(), 29);
    }
}
