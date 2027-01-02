//! UI overlay rendering methods for `WgpuRenderer`.

use super::super::glyph_atlas::{AnyAtlasEntry, GlyphAtlasHandle, SubpixelRequest, WgpuGlyphAtlas};
use super::super::vertex::{GlyphVertex, RectVertex};
use super::WgpuRenderer;
use super::geometry::add_rect;
use super::paint::color_pass;
use romacs_display_protocol::px;
use romacs_display_protocol::types::Color;

/// One shaped span in a `BadgeLine`. When `slot` is set, the span reserves at
/// least `slot`'s width and vertical bounds and right-aligns `text` inside it.
pub(super) struct BadgePiece<'a> {
    pub text: &'a str,
    pub ink: Color,
    pub slot: Option<&'a str>,
}

/// One line in the existing overlay glyph atlas. Positions and bounds are
/// in device pixels relative to the line's left edge and baseline.
pub(super) struct BadgeLine {
    glyphs: Vec<(GlyphAtlasHandle, f32, [f32; 4])>,
    pub width: f32,
    top: f32,
    bottom: f32,
}

impl BadgeLine {
    pub(super) fn height(&self) -> f32 {
        self.bottom - self.top
    }

    pub(super) fn center_from_baseline(&self) -> f32 {
        self.top.midpoint(self.bottom)
    }

    fn into_glyphs(self, origin: [f32; 2], scale: f32) -> Vec<OverlayGlyph> {
        let baseline = origin[1] / scale;
        self.glyphs
            .into_iter()
            .map(|(handle, x, color)| OverlayGlyph {
                entry: handle.entry,
                x: (origin[0] + x) / scale,
                baseline,
                color,
            })
            .collect()
    }
}

#[derive(Clone, Copy)]
struct RunExtent {
    left_overhang: f32,
    right: f32,
    top: f32,
    bottom: f32,
}

impl RunExtent {
    fn of(handle: GlyphAtlasHandle) -> Self {
        let (metrics, rect) = (handle.entry.metrics(), handle.entry.rect());
        Self {
            left_overhang: (-metrics.bearing_x).max(0.0),
            right: handle.advance_width.max(metrics.bearing_x + px::of(rect.width())),
            top: -metrics.bearing_y,
            bottom: px::of(rect.height()) - metrics.bearing_y,
        }
    }

    fn width(self) -> f32 {
        self.left_overhang + self.right
    }
}

struct Preview<'a> {
    bounds: romacs_display_protocol::Rect,
    origin: f32,
    map: &'a romacs_font::preedit::Preedit,
}

impl Preview<'_> {
    fn glyphs(
        &self,
        extent: RunExtent,
        scale: f32,
        first: AnyAtlasEntry,
        rest: &[AnyAtlasEntry],
    ) -> Vec<OverlayGlyph> {
        // Center the actual ink above the underline, including marks and descenders.
        let center = extent.top.midpoint(extent.bottom) / scale;
        let baseline = (self.bounds.y + (self.bounds.height - 2.0) * 0.5 - center).round();
        std::iter::once(first)
            .chain(rest.iter().copied())
            .map(|entry| OverlayGlyph { entry, x: self.origin, baseline, color: [1.0; 4] })
            .collect()
    }

    fn marks(&self, vertices: &mut Vec<RectVertex>, cursor: Option<(usize, usize)>) {
        let Some((a, b)) = cursor else { return };
        let row = self.bounds;
        if a == b {
            let x = self.origin + self.map.caret(a);
            add_rect(vertices, x, row.y, 1.5, row.height - 2.0, &Color::WHITE.srgb_to_linear());
        } else {
            let color = Color::rgb(0.20, 0.41, 0.72).srgb_to_linear();
            for interval in self.map.selection(a, b) {
                add_rect(vertices, self.origin + interval.start, row.y,
                    interval.end - interval.start, row.height - 2.0, &color);
            }
        }
    }
}

struct OverlayGlyph {
    entry: AnyAtlasEntry,
    x: f32,
    baseline: f32,
    color: [f32; 4],
}

impl OverlayGlyph {
    fn vertices(&self, scale: f32) -> [GlyphVertex; 6] {
        let (metrics, content, uv) = (self.entry.metrics(), self.entry.rect(), self.entry.uv());
        let left = self.x + metrics.bearing_x / scale;
        let top = self.baseline - metrics.bearing_y / scale;
        let right = left + px::of(content.width()) / scale;
        let bottom = top + px::of(content.height()) / scale;
        GlyphVertex::quad(
            [left, top, right, bottom],
            [uv.min()[0], uv.min()[1], uv.max()[0], uv.max()[1]],
            self.color,
        )
    }
}

impl WgpuRenderer {
    fn shape_badge_run(
        &self,
        atlas: &mut WgpuGlyphAtlas,
        face: &romacs_display_protocol::Face,
        text: &str,
    ) -> Option<GlyphAtlasHandle> {
        // The composed atlas retains the shaped runs and pins the
        // pages on a cache hit, even across a long still interval.
        atlas.get_or_create_composed_atlas(
            &self.device,
            &self.queue,
            text,
            face.id,
            face.font_size.to_bits(),
            Some(face),
            SubpixelRequest::Disabled,
        )
    }

    pub(super) fn shape_badge_line(
        &self,
        atlas: &mut WgpuGlyphAtlas,
        face: &romacs_display_protocol::Face,
        pieces: &[BadgePiece<'_>],
        gap: f32,
    ) -> Option<BadgeLine> {
        if pieces.is_empty() {
            return None;
        }
        let mut line = BadgeLine {
            glyphs: Vec::with_capacity(pieces.len()),
            width: 0.0,
            top: f32::INFINITY,
            bottom: f32::NEG_INFINITY,
        };
        for (index, piece) in pieces.iter().enumerate() {
            if index > 0 {
                line.width += gap;
            }
            let handle = self.shape_badge_run(atlas, face, piece.text)?;
            let actual = RunExtent::of(handle);
            let (slot_w, origin, top, bottom) = match piece.slot {
                Some(template) => {
                    let template = RunExtent::of(self.shape_badge_run(atlas, face, template)?);
                    let slot_w = template.width().max(actual.width()).ceil();
                    let origin = (line.width + slot_w - actual.right).max(line.width + actual.left_overhang);
                    (
                        slot_w,
                        origin,
                        actual.top.min(template.top),
                        actual.bottom.max(template.bottom),
                    )
                }
                None => (
                    actual.width(),
                    line.width + actual.left_overhang,
                    actual.top,
                    actual.bottom,
                ),
            };
            line.top = line.top.min(top);
            line.bottom = line.bottom.max(bottom);
            line.glyphs
                .push((handle, origin, [piece.ink.r, piece.ink.g, piece.ink.b, 1.0]));
            line.width += slot_w;
        }
        Some(line)
    }

    pub(super) fn draw_badge_line(
        &mut self,
        view: &wgpu::TextureView,
        atlas: &WgpuGlyphAtlas,
        line: BadgeLine,
        origin: [f32; 2],
        screen: [f32; 2],
    ) {
        let scale = self.scale_factor;
        let glyphs = line.into_glyphs(origin, scale);
        let draw = self.parameters(screen.map(|edge| edge / scale));
        self.render_overlay_glyphs(view, &glyphs, atlas, &draw);
    }

    /// Batch adjacent glyphs on the same atlas page without changing paint order.
    fn render_overlay_glyphs(
        &mut self,
        view: &wgpu::TextureView,
        glyphs: &[OverlayGlyph],
        atlas: &WgpuGlyphAtlas,
        draw: &super::draw::DrawParameters,
    ) {
        let vertices: Vec<_> = glyphs
            .iter()
            .map(|glyph| glyph.vertices(self.scale_factor))
            .collect();
        let Some(buffer) = self
            .arenas
            .glyph
            .upload(&self.device, &self.queue, vertices.as_flattened())
        else {
            return;
        };
        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor {
                label: Some("Overlay Glyph Encoder"),
            });
        {
            let mut pass = color_pass(&mut encoder, view, "Overlay Glyph Pass", wgpu::LoadOp::Load, None);
            pass.set_bind_group(0, draw.binding(), &[]);
            pass.set_vertex_buffer(0, buffer.buffer_slice());
            let mut end = 0;
            for batch in glyphs.chunk_by(|a, b| a.entry.page_id_value() == b.entry.page_id_value()) {
                let entry = batch[0].entry;
                let start = end;
                end += crate::vertex::draw_count(batch) * 6;
                let binding = match atlas.atlas_bind_group(entry) {
                    Ok(group) => group,
                    Err(err) => {
                        tracing::warn!(?err, "skipping stale overlay glyph batch");
                        continue;
                    }
                };
                pass.set_pipeline(if matches!(entry, AnyAtlasEntry::Color(_)) {
                    &self.pipelines.opaque_image
                } else {
                    &self.pipelines.glyph
                });
                pass.set_bind_group(1, binding, &[]);
                pass.draw(start..end, 0..1);
            }
        }
        self.submit_commands([encoder.finish()]);
    }

    /// The range uses UTF-8 bytes from the IME, independent of buffer point.
    pub fn render_ime_composition(
        &mut self,
        view: &wgpu::TextureView,
        text: &str,
        cursor: Option<(usize, usize)>,
        cursor_x: f32,
        cursor_y: f32,
        cursor_height: f32,
        atlas: &mut WgpuGlyphAtlas,
        surface_width: u32,
        surface_height: u32,
    ) -> Option<f32> {
        if text.is_empty() { return None; }
        let scale = self.scale_factor;
        let screen = px::of(surface_width) / scale;
        let draw = self.parameters([screen, px::of(surface_height) / scale]);
        let face = atlas.default_face();
        let (handle, tiles) = atlas.preedit_run(&self.device, &self.queue, text, face.as_deref())?;
        let map = &tiles.map;
        let extent = RunExtent::of(handle);
        let width = (extent.width() / scale).max(map.width + extent.left_overhang / scale) + 4.0;
        let anchor = if map.rtl { cursor_x - width } else { cursor_x };
        let padding = 2.0 + extent.left_overhang / scale;
        let x = if width > screen {
            let focus = cursor.map_or(0, |(start, _)| start);
            (screen * 0.5 - padding - map.caret(focus)).clamp(screen - width, 0.0)
        } else {
            anchor.clamp(0.0, screen - width)
        };
        let bounds = romacs_display_protocol::Rect::new(x, cursor_y, width, cursor_height);
        let origin = x + padding;
        let preview = Preview { bounds, origin, map };
        self.preedit_background(view, &preview, cursor, &draw);
        let glyphs = preview.glyphs(extent, scale, handle.entry, &tiles.rest);
        self.render_overlay_glyphs(view, &glyphs, atlas, &draw);
        cursor.map(|(at, _)| origin + map.caret(at))
    }

    fn preedit_background(
        &mut self,
        view: &wgpu::TextureView,
        preview: &Preview<'_>,
        cursor: Option<(usize, usize)>,
        draw: &super::draw::DrawParameters,
    ) {
        let bounds = preview.bounds;
        let background = Color::new(0.15, 0.15, 0.2, 0.95).srgb_to_linear();
        let underline = Color::new(0.4, 0.6, 1.0, 1.0).srgb_to_linear();
        let mut vertices: Vec<RectVertex> = Vec::with_capacity(12);
        add_rect(
            &mut vertices,
            bounds.x,
            bounds.y,
            bounds.width,
            bounds.height,
            &background,
        );
        add_rect(
            &mut vertices,
            bounds.x,
            bounds.bottom() - 2.0,
            bounds.width,
            2.0,
            &underline,
        );
        preview.marks(&mut vertices, cursor);
        let Some(buffer) = self.arenas.rect.upload(&self.device, &self.queue, &vertices) else {
            return;
        };
        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor {
                label: Some("IME Preedit Rect Encoder"),
            });
        {
            let mut pass = color_pass(
                &mut encoder,
                view,
                "IME Preedit Rect Pass",
                wgpu::LoadOp::Load,
                None,
            );
            pass.set_pipeline(&self.pipelines.rect);
            pass.set_bind_group(0, draw.binding(), &[]);
            pass.set_vertex_buffer(0, buffer.buffer_slice());
            pass.draw(0..crate::vertex::draw_count(&vertices), 0..1);
        }
        self.submit_commands([encoder.finish()]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::glyph_atlas::types::{AtlasContentRect, AtlasEntry, GlyphMetrics, PageId, UvRect};
    use std::num::NonZeroU32;

    fn glyph() -> GlyphAtlasHandle {
        let side = NonZeroU32::new(15).unwrap();
        let rect = AtlasContentRect::new(0, 0, side, side);
        let uv = UvRect::from_content_rect(rect, 64);
        let metrics = GlyphMetrics { bearing_x: -3.75, bearing_y: 9.375, advance_width: 12.0 };
        let entry = AtlasEntry::new(PageId::new(NonZeroU32::MIN), 0, rect, uv, metrics);
        GlyphAtlasHandle { entry: AnyAtlasEntry::Alpha(entry), advance_width: metrics.advance_width }
    }

    #[test]
    fn badge_preserves_the_fractional_device_baseline() {
        let line = BadgeLine {
            glyphs: vec![(glyph(), 3.75, [1.0; 4])],
            width: 15.75,
            top: -9.375,
            bottom: 5.625,
        };
        let glyphs = line.into_glyphs([9.0, 18.75], 1.5);
        let quad = glyphs[0].vertices(1.5);
        assert_eq!((quad[0].position, quad[2].position), ([6.0, 6.25], [16.0, 16.25]));
    }

    #[test]
    fn preedit_rounds_the_logical_baseline_before_applying_bearings() {
        let preview = Preview {
            bounds: romacs_display_protocol::Rect::new(3.5, 6.25, 16.6, 16.0),
            origin: 8.5,
            map: &romacs_font::preedit::Preedit::default(),
        };
        let handle = glyph();
        let glyphs = preview.glyphs(RunExtent::of(handle), 1.25, handle.entry, &[]);
        let quad = glyphs[0].vertices(1.25);
        assert_eq!((quad[0].position, quad[2].position), ([5.5, 7.5], [17.5, 19.5]));
    }
}
