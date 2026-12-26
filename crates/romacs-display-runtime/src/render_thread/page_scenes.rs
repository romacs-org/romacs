//! Page scenes: what the GPU draws over a block of a window's text in place
//! of its cells: the *Romacs* landing.  The block is a text animation's
//! (`romacs_display_protocol::text_animation`), so Lisp changes nothing to
//! get it, and the cells it laid out stay in the buffer as its text and are
//! what a display without a GPU draws.
//!
//! The landing is a mark, a shader surface the frame shows as one glyph, and
//! a wordmark, an overlay on that (`MotionOverlay`).  Both are functions of
//! the animation's motion time, so a pause, a hidden window or a lost focus
//! stops them, never catching up.  Nothing runs in the evaluator.  A mark
//! whose uniforms did not change is not drawn again.

pub(crate) mod landing;

use romacs_display_protocol::px;
use std::sync::atomic::{AtomicU32, Ordering};

use kurbo::{Rect, Size};
use romacs_display_protocol::Color;
use romacs_display_protocol::frame_glyphs::{FrameGlyph, FrameGlyphBuffer, GlyphRowRole};
use romacs_display_protocol::text_animation::{LogoColours, MotionOverlay, TextAnimation, TextAnimationKind};
use romacs_display_protocol::types::{FaceId, Point, SurfaceId};
use romacs_renderer_wgpu::WgpuRenderer;

/// Surfaces page scenes own come from here up, far above the ids the
/// evaluator and the model store hand out.
const FIRST_SURFACE: u32 = 0xF000_0000;

fn next_surface() -> u32 {
    static NEXT: AtomicU32 = AtomicU32::new(FIRST_SURFACE);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

/// Where a text animation's block lies in its frame.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Block {
    /// The block's top left in frame coordinates (above the window when it
    /// is scrolled past its first rows).
    pub origin: kurbo::Point,
    pub cell: Size,
    pub clip: Option<romacs_display_protocol::types::Rect>,
    pub window: romacs_display_protocol::types::DisplayWindowId,
    pub face: FaceId,
}

/// ANIMATION's block in FRAME: placed from one of its text glyphs, as
/// `text_animation::paint` places its cells.
pub(crate) fn block(frame: &FrameGlyphBuffer, animation: &TextAnimation) -> Option<Block> {
    let in_window = |glyph: &FrameGlyph| matches!(glyph,
        FrameGlyph::Char { slot_id, row_role, composed: None, .. }
            if row_role.is_text_row() && slot_id.window_id.get().cast_unsigned() == animation.window);
    let first = frame.glyphs().filter(|glyph| in_window(glyph)).fold(None, |origin: Option<(u32, u16)>, glyph| {
        let FrameGlyph::Char { slot_id, .. } = glyph else { return origin };
        Some(origin.map_or((slot_id.row, slot_id.col), |(r, c)| (r.min(slot_id.row), c.min(slot_id.col))))
    })?;
    // A glyph inside the block: its row and column fix the block's corner.
    frame.glyphs().filter(|glyph| in_window(glyph)).find_map(|glyph| {
        let FrameGlyph::Char { slot_id, x, y, height, clip_rect, face_id, window_id, .. } = &glyph else { return None };
        let row = i64::from(slot_id.row) - i64::from(first.0) - i64::from(animation.top);
        let col = i64::from(slot_id.col) - i64::from(first.1);
        ((0..i64::from(animation.rows)).contains(&row) && (0..i64::from(animation.cols)).contains(&col)).then(|| {
            let cell = Size::new(f64::from(frame.char_width), f64::from(*height));
            Block {
                origin: kurbo::Point::new(f64::from(*x) - px::signed64(col) * cell.width, f64::from(*y) - px::signed64(row) * cell.height),
                cell,
                clip: *clip_rect,
                window: *window_id,
                face: *face_id,
            }
        })
    })
}

/// The surfaces a landing draws its mark with.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Surfaces {
    field: u32,
    mark: u32,
}

/// A low-pass filter on the animation clock. A repaint while paused
/// samples the same tilt, even if the pointer has crossed the window.
#[derive(Default)]
struct Tilt {
    time: f64,
    angles: [f32; 2],
    /// The mark in frame pixels and the clip its window shows it in, as last
    /// drawn; none before.
    mark: Option<(Rect, Option<romacs_display_protocol::Rect>)>,
}

/// Nearer its goal than this many degrees, the mark stands there.
const LEVEL: f32 = 0.05;

impl Tilt {
    /// The angles that lean the mark, as last drawn, toward POINTER: level
    /// when that is elsewhere.
    fn goal(&self, pointer: Option<Point>) -> [f32; 2] {
        let Some((mark, clip)) = self.mark else { return [0.0; 2] };
        pointer.filter(|&p| clip.is_none_or(|clip| clip.contains(p))).map_or([0.0; 2], |p| {
            let at = kurbo::Point::new(f64::from(p.x), f64::from(p.y));
            if !mark.contains(at) { return [0.0; 2]; }
            let offset = (at - mark.center()) / mark.height();
            [px::narrow((offset.x * 17.0).clamp(-8.0, 8.0)), px::narrow(offset.y * 12.0)]
        })
    }

    /// Whether POINTER still moves the mark.
    fn leans(&self, pointer: Option<Point>) -> bool {
        self.angles.iter().zip(self.goal(pointer)).any(|(angle, goal)| (goal - angle).abs() > LEVEL)
    }

    fn sample(&mut self, moved: f64, pointer: Option<Point>) -> [f32; 2] {
        if moved < self.time { self.angles = [0.0; 2]; } // Its motion started over.
        let dt = moved - self.time;
        self.time = moved;
        let weight = 1.0 - px::narrow((-dt.max(0.0) * 8.0).exp());
        let goal = self.goal(pointer);
        for (angle, goal) in self.angles.iter_mut().zip(goal) {
            *angle += weight * (goal - *angle);
        }
        self.angles
    }
}

/// One animation's scene and what it last drew.
pub(crate) struct PageScene {
    surfaces: Surfaces,
    /// The scale its surfaces were made at.
    scale: f32,
    tilt: Tilt,
    /// The mark's uniforms as its surface has them.
    uniforms: Option<landing::SurfaceValues>,
    /// The mark surface's logical size, once created.
    mark_size: Option<(u32, u32)>,
    /// Where it draws in its block, while that shows.
    pub(crate) shown: Option<landing::Geometry>,
    /// The GPU refused it: the animation is drawn in cells from now on.
    pub(crate) failed: bool,
}

/// What a frame draws a scene as, and the frame rectangle that covers.
pub(crate) struct Picture {
    pub at: Rect,
    pub mark: FrameGlyph,
    pub word: MotionOverlay,
}

impl PageScene {
    pub(crate) fn new() -> Self {
        Self {
            surfaces: Surfaces { field: next_surface(), mark: next_surface() },
            scale: 0.0,
            tilt: Tilt::default(),
            uniforms: None,
            mark_size: None,
            shown: None,
            failed: false,
        }
    }

    /// Whether the mark has yet to turn to POINTER, or back from it.
    pub(crate) fn leans(&self, pointer: Option<Point>) -> bool {
        self.tilt.leans(pointer)
    }

    /// Free what the renderer holds for it.
    pub(crate) fn free(self, renderer: &mut WgpuRenderer) {
        self.free_surfaces(renderer);
        renderer.free_wordmarks();
    }

    fn free_surfaces(&self, renderer: &mut WgpuRenderer) {
        renderer.free_surface(self.surfaces.field);
        renderer.free_surface(self.surfaces.mark);
    }

    /// Bring the mark's surface to motion time MOVED for ANIMATION's block
    /// in FRAME; it renders with the renderer's other shader surfaces.
    pub(crate) fn prepare(&mut self, frame: &FrameGlyphBuffer, animation: &TextAnimation, moved: f64,
                          pointer: Option<Point>, scale: f32, renderer: &mut WgpuRenderer) {
        self.shown = None;
        let Some((colours, turn, age)) = playing(animation, moved) else { return };
        let Some(block) = block(frame, animation) else { return };
        // Laid out in the cells as drawn, which may be taller than the
        // frame's character height Lisp sized the braille by.
        let cell_aspect = block.cell.width / block.cell.height;
        let view = romacs_logo::View { cols: animation.cols as usize, rows: animation.rows as usize, cell_aspect };
        let Some(geometry) = landing::geometry(view, block.cell, colours.ribbon.is_some()) else { return };
        let sources = (landing::field_wgsl(), landing::mark_wgsl());
        if !self.ensure_surfaces(sources, geometry.mark_size(), scale, renderer) { return; }
        let mut uniforms = landing::uniforms(&geometry, colours, turn, age);
        if age.is_some() {
            self.tilt.mark = Some((geometry.mark + block.origin.to_vec2(), block.clip));
            let [yaw, pitch] = self.tilt.sample(moved, pointer);
            uniforms[0][0] += yaw;
            uniforms[1][0] += pitch;
        } else {
            self.tilt = Tilt::default();
        }
        self.send(uniforms, renderer);
        self.shown = Some(geometry);
    }

    /// Give the mark's surface the UNIFORMS it does not have yet.
    fn send(&mut self, uniforms: landing::SurfaceValues, renderer: &mut WgpuRenderer) {
        for (i, value) in uniforms.iter().enumerate() {
            if self.uniforms.as_ref().map(|held| &held[i]) != Some(value) {
                renderer.set_surface_uniform(self.surfaces.mark, &format!("u{i}"), *value);
            }
        }
        self.uniforms = Some(uniforms);
    }

    /// What FRAME draws for ANIMATION, MOVED seconds into its motion, over
    /// BLOCK, once prepared.
    pub(crate) fn picture(&self, frame: &FrameGlyphBuffer, animation: &TextAnimation, moved: f64, block: &Block) -> Option<Picture> {
        let geometry = self.shown.filter(|_| !self.failed)?;
        let (_, turn, age) = playing(animation, moved)?;
        let at = geometry.placement + block.origin.to_vec2();
        let clip = clipped(at, block.clip);
        let mut kind = animation.kind.clone();
        if let TextAnimationKind::Logo { colours, .. } | TextAnimationKind::LaunchLogo { colours } = &mut kind {
            colours.word = dimmed(frame, clip, colours.word);
        }
        // The loading screen's letters came in with the entrance, which it
        // starts after.
        let still = age.is_none() || turn == landing::Turn::Forever;
        let rect = frame_rect(geometry.word + block.origin.to_vec2());
        Some(Picture {
            at,
            mark: self.mark(block, frame_rect(geometry.mark + block.origin.to_vec2()), clip),
            word: MotionOverlay { kind, rect, clip: Some(clip), strike: 0.0, moved, still },
        })
    }

    /// The glyph that shows the mark's surface in RECT over BLOCK, cut to CLIP.
    fn mark(&self, block: &Block, rect: romacs_display_protocol::Rect, clip: romacs_display_protocol::Rect) -> FrameGlyph {
        FrameGlyph::Surface {
            window_id: block.window,
            row_role: GlyphRowRole::Text,
            clip_rect: Some(clip),
            slot_id: None,
            surface_id: SurfaceId::new(self.surfaces.mark),
            presentation: romacs_display_protocol::SurfacePresentation::default(),
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height,
            face_id: block.face,
            box_vertical_edges: romacs_display_protocol::face::BoxVerticalEdges::default(),
        }
    }

    /// Bring the field and the mark surfaces, drawn by SOURCES, to SIZE and
    /// SCALE; whether the mark can draw.  A new field renders at once, so the
    /// mark created after it samples a finished field in this very frame: no
    /// later frame may come to finish it (a still landing asks for none).
    fn ensure_surfaces(&mut self, (field_wgsl, mark_wgsl): (&str, &str), size: (u32, u32), scale: f32, renderer: &mut WgpuRenderer) -> bool {
        let Surfaces { field, mark } = self.surfaces;
        if self.scale.to_bits() != scale.to_bits() || !renderer.has_surface(field) {
            self.free_surfaces(renderer);
            (self.scale, self.mark_size) = (scale, None);
            let (width, height) = landing::field_size();
            let created = renderer.create_shader_surface(field, field_wgsl, &[], width, height, None, Some(scale));
            if !self.accepted(&created, renderer) { return false; }
            renderer.process_shader_surfaces();
        }
        if renderer.has_surface(mark) && self.mark_size.is_some() {
            let resized = self.mark_size == Some(size) || renderer.resize_shader_surface(mark, size.0, size.1);
            self.mark_size = resized.then_some(size);
            return resized;
        }
        self.uniforms = None;
        let created = renderer.create_shader_surface(mark, mark_wgsl, &landing::surface_layout(), size.0, size.1, Some(field), Some(scale));
        self.mark_size = Some(size);
        self.accepted(&created, renderer)
    }

    /// Whether the GPU took a surface; if not, the scene fails and holds none.
    fn accepted(&mut self, created: &Result<(), String>, renderer: &mut WgpuRenderer) -> bool {
        if let Err(error) = created {
            tracing::warn!("landing surface: {error}");
            self.failed = true;
            self.free_surfaces(renderer);
        }
        created.is_ok()
    }
}

/// ANIMATION's colours, how long its mark turns and how old it is MOVED
/// seconds into its motion, no age where it is still; None for a kind that is
/// drawn as its cells.
fn playing(animation: &TextAnimation, moved: f64) -> Option<(LogoColours, landing::Turn, Option<f64>)> {
    let (colours, turn, begun) = match animation.kind {
        TextAnimationKind::Logo { colours, .. } => (colours, landing::Turn::Once, 0),
        TextAnimationKind::LaunchLogo { colours } => (colours, landing::Turn::Forever, romacs_logo::landing::ENTRANCE_MS),
        _ => return None,
    };
    Some((colours, turn, (!animation.still).then(|| moved + std::time::Duration::from_millis(begun).as_secs_f64())))
}

fn frame_rect(r: Rect) -> romacs_display_protocol::Rect {
    romacs_display_protocol::Rect::new(px::narrow(r.x0), px::narrow(r.y0), px::narrow(r.width()), px::narrow(r.height()))
}

/// The part of AT inside CLIP.
fn clipped(at: Rect, clip: Option<romacs_display_protocol::Rect>) -> romacs_display_protocol::Rect {
    let within = clip.map_or(at, |c| Rect::new(f64::from(c.x), f64::from(c.y), f64::from(c.right()), f64::from(c.bottom())));
    frame_rect(at.intersect(within))
}

/// RGB, drawn AT a place in FRAME, as its pane shows it: an overlay is drawn
/// after the panes, which dim the rest of an unselected window.
fn dimmed(frame: &FrameGlyphBuffer, at: romacs_display_protocol::Rect, rgb: [u8; 3]) -> [u8; 3] {
    let centre = Point::new(at.x + at.width / 2.0, at.y + at.height / 2.0);
    let Some(pane) = frame.panes.iter().find(|pane| pane.dim > 0.0 && pane.bounds.contains(centre)) else { return rgb };
    let [r, g, b] = rgb;
    let (ink, back) = (Color::from_pixel(u32::from_be_bytes([255, r, g, b])), frame.background);
    [(ink.r, back.r), (ink.g, back.g), (ink.b, back.b)]
        .map(|(ink, back)| Color::linear_component_to_srgb_u8(ink + (back - ink) * pane.dim))
}

impl super::RenderApp {
    /// Bring the drawing window's scenes to their motion time, before the
    /// shader surfaces render.
    pub(super) fn prepare_page_scenes(&mut self, id: u64) {
        let gpu = self.render_policy.allows_dynamic_effects();
        let (Some(renderer), Some(window)) = (self.renderer.as_mut(), self.frame_windows.get_mut(id)) else {
            return;
        };
        let scale = px::narrow(window.scale_factor());
        let pointer = window.render.pointer();
        let compositor = &mut window.render.compositor;
        if let Some(frame) = compositor.current_frame.as_ref() {
            compositor.text_animations.prepare_scenes(frame, gpu, pointer, scale, renderer);
        }
    }
}

#[cfg(test)]
#[path = "page_scenes/tests/page_scenes_test.rs"]
mod tests;
