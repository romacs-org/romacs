//! Which `(surface :id ID ...)` glyph a pointer is over, and where in it.
//!
//! The one route from a pointer position to a surface: placed as the
//! renderer draws it (`surface_place`), the pointer names a point of its
//! texture. A shader's `iMouse` takes that point as a fraction, and a
//! surface whose pixels another process draws (a browser page) takes it in
//! the texture's device pixels from its top-left, as its producer laid
//! them out.

use romacs_display_protocol::PresentationFramePoint;
use romacs_display_protocol::frame_glyphs::FrameGlyph;
use romacs_display_protocol::surface_fit::{SurfaceFit, surface_clip, surface_hit_uv, surface_place};

use super::super::RenderApp;
use super::super::frame_windows::{GuiFrameRenderState, GuiFrameWindowState};

/// What the hit test reads of the surfaces drawn: each one's default fit
/// and texture size, from the renderer that draws them, at SCALE device
/// pixels per logical one. A surface the renderer does not hold (or with
/// no renderer) stretches over its glyph, as it would draw.
#[derive(Clone, Copy)]
pub(in crate::render_thread) struct Surfaces<'a> {
    pub renderer: Option<&'a romacs_renderer_wgpu::WgpuRenderer>,
    pub scale: f32,
}

impl Surfaces<'_> {
    /// Surface ID's default fit and texture size, for a glyph `size`
    /// logical pixels.
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a glyph edge in device pixels is at most 16384 x 4")]
    fn geometry(self, id: u32, (width, height): (f32, f32)) -> (SurfaceFit, (u32, u32)) {
        let stretched = || (SurfaceFit::Fill, ((width * self.scale).round() as u32, (height * self.scale).round() as u32));
        self.renderer.and_then(|renderer| renderer.surface_geometry(id)).unwrap_or_else(stretched)
    }
}

/// A pointer over surface `surface`: the texture point under it, `uv` in
/// `[0, 1)`, of a texture `texture` device pixels in size.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(in crate::render_thread) struct SurfaceHit {
    pub surface: u32,
    pub uv: (f32, f32),
    pub texture: (u32, u32),
}

impl SurfaceHit {
    /// The place in the texture's device pixels from its top-left.
    #[expect(clippy::cast_precision_loss, reason = "a texture edge is at most 16384 pixels")]
    pub fn device(self) -> (f32, f32) { (self.uv.0 * self.texture.0 as f32, self.uv.1 * self.texture.1 as f32) }
}

/// The topmost surface glyph of GLYPHS under POINT (the
/// `webview_glyph_hit_test` mirror), placed as it draws (`surface_place`,
/// the renderer's own) and within its clip rect: a point on a clipped-away
/// part or a letterbox bar reaches what lies beneath.
///
/// Takes the witnessed point: a raw surface position stops naming the place
/// a user points at the moment the surface's pane starts moving.
pub(in crate::render_thread) fn surface_hit(glyphs: &romacs_display_protocol::Glyphs, point: PresentationFramePoint, surfaces: Surfaces<'_>) -> Option<SurfaceHit> {
    let point = point.in_frame_space();
    if !glyphs.has_surfaces() { return None; }
    glyphs.iter().rev().find_map(|glyph| {
        let FrameGlyph::Surface { surface_id, presentation, x, y, width, height, clip_rect, .. } = glyph else { return None };
        let surface = surface_id.get();
        let (fit, texture) = surfaces.geometry(surface, (*width, *height));
        let placed = surface_place(*presentation, fit, (*x, *y, *width, *height), texture, surfaces.scale)?;
        let uv = surface_hit_uv(surface_clip(placed, clip_rect.as_ref())?, point.x(), point.y())?;
        Some(SurfaceHit { surface, uv, texture })
    })
}

/// Whether POINT falls on any chrome pill (`rounded_fills`) drawn over the
/// frame's media, as it is drawn and as the VM hits it
/// (`RoundedFill::contains`, its corners' cutouts outside), so surface
/// clicks never fire through a floating pill and do through its corners.
fn covered_by_pill(frame: &romacs_display_protocol::FrameGlyphBuffer, point: PresentationFramePoint) -> bool {
    let p = point.in_frame_space();
    let at = romacs_display_protocol::Point::new(p.x(), p.y());
    frame.rounded_fills.iter().any(|fill| fill.contains(at))
}

impl RenderApp {
    /// The shader surface under a pointer at frame-local `(x, y)` of frame
    /// `target_fid`, as SURFACES draws it, and the texture point under it:
    /// `(surface_id, u, v)`, what a shader's `iMouse` and a document take.
    ///
    /// Press and hover both come through here, so the two cannot answer
    /// differently about the same pixel.
    pub(in crate::render_thread) fn surface_target_for_frame_window(
        render: &GuiFrameRenderState,
        target_fid: u64,
        (x, y): (f32, f32),
        surfaces: Surfaces<'_>,
    ) -> Option<(u32, f32, f32)> {
        let (frame, point) = render.glyph_hit_target(target_fid, x, y)?;
        if covered_by_pill(frame, point) { return None; }
        surface_hit(&frame.glyphs, point, surfaces).map(|hit| (hit.surface, hit.uv.0, hit.uv.1))
    }

    /// The surface under the pointer at `window_state`'s logical `(x, y)`,
    /// in its child frames first, as SURFACES draws it, and where in it, in
    /// device pixels of its texture from its top-left: `(surface_id, x, y)`,
    /// what a page's producer takes.
    #[cfg_attr(not(test), expect(dead_code, reason = "the browser's pointer forwarding, next, calls it"))]
    pub(in crate::render_thread) fn surface_at_window_point(window_state: &GuiFrameWindowState, x: f32, y: f32, surfaces: Surfaces<'_>) -> Option<(u32, f32, f32)> {
        let (frame_x, frame_y, target) = Self::pointer_target_for_frame_window(window_state, x, y);
        let (frame, point) = window_state.render.glyph_hit_target(target, frame_x, frame_y)?;
        if covered_by_pill(frame, point) { return None; }
        let hit = surface_hit(&frame.glyphs, point, surfaces)?;
        let (device_x, device_y) = hit.device();
        Some((hit.surface, device_x, device_y))
    }

    /// What the hit test reads of this app's surfaces, at `window_state`'s scale.
    pub(in crate::render_thread) fn surfaces_of<'a>(renderer: Option<&'a romacs_renderer_wgpu::WgpuRenderer>, window_state: &GuiFrameWindowState) -> Surfaces<'a> {
        Surfaces { renderer, scale: scale_of(window_state) }
    }
}

/// `window_state`'s device pixels per logical one, as placement reads it.
#[expect(clippy::cast_possible_truncation, reason = "a display scale factor fits in f32")]
pub(in crate::render_thread) fn scale_of(window_state: &GuiFrameWindowState) -> f32 { window_state.scale_factor() as f32 }
