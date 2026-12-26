//! The landing's wordmark as a GPU mask: its six letters rasterized once for
//! the size the word has and the fraction of a pixel it rests on, so they are
//! sharp at rest, each in a strip of its own, so each rises and fades as one
//! quad.

use super::WgpuRenderer;
use crate::vertex::GlyphVertex;
use kurbo::{Affine, BezPath, Shape as _};
use romacs_display_protocol::text_animation::LETTER_RISE;
use romacs_display_protocol::{Rect, px};
use std::fmt::Write as _;
use std::sync::OnceLock;

/// The places in a pixel a word can rest in, along each axis: a sixteenth of
/// one off at most, which does not show.
const STEPS: f64 = 8.0;
/// Words kept, each one size and place on the pixels: every place a word
/// scrolls through, and a word that stands beside it.
const WORD_SLOTS: usize = 9;
/// Clear pixels round each letter, so a quad between two pixels takes in
/// nothing of the letter beside it.
const PAD: f64 = 1.0;

/// The letters' outlines, the word one high from its top left.
fn letters() -> &'static [BezPath] {
    static LETTERS: OnceLock<Vec<BezPath>> = OnceLock::new();
    LETTERS.get_or_init(|| {
        let paths: Vec<_> = romacs_logo::wordmark_paths().into_iter()
            .map(|d| BezPath::from_svg(d).unwrap_or_default()).collect();
        let bounds = paths.iter().map(kurbo::Shape::bounding_box).reduce(|a, b| a.union(b)).unwrap_or_default();
        let fit = Affine::scale(1.0 / bounds.height().max(f64::EPSILON)) * Affine::translate(-bounds.origin().to_vec2());
        paths.into_iter().map(|path| fit * path).collect()
    })
}

/// Where a word rests: its height in device pixels and how far past a whole
/// one its top left is.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Rest {
    height: f64,
    offset: kurbo::Vec2,
}

/// A letter's strip at rest, from the whole pixel its word starts in, and
/// where it starts across the mask.
struct Strip {
    at: kurbo::Rect,
    left: f64,
}

impl Rest {
    /// WORD's, device pixels, with the whole pixel it starts in.
    fn of(word: Rect) -> (kurbo::Vec2, Self) {
        let [x, y] = [word.x, word.y].map(|v| (f64::from(v) * STEPS).round() / STEPS);
        let whole = kurbo::Vec2::new(x.floor(), y.floor());
        (whole, Self { height: f64::from(word.height), offset: kurbo::Vec2::new(x, y) - whole })
    }

    fn strips(&self) -> Vec<Strip> {
        let mut left = 0.0;
        letters().iter().map(|letter| {
            let at = self.placed().transform_rect_bbox(letter.bounding_box()).expand().inflate(PAD, PAD);
            let strip = Strip { at, left };
            left += at.width();
            strip
        }).collect()
    }

    fn placed(&self) -> Affine {
        Affine::translate(self.offset) * Affine::scale(self.height)
    }

    /// The mask's extent for STRIPS.
    fn size(strips: &[Strip]) -> (u32, u32) {
        let width = strips.last().map_or(0.0, |strip| strip.left + strip.at.width());
        let height = strips.iter().map(|strip| strip.at.height()).fold(0.0, f64::max);
        (px::extent64(width), px::extent64(height))
    }

    /// The mask of STRIPS, white on nothing.
    fn svg(&self, strips: &[Strip]) -> String {
        let (width, height) = Self::size(strips);
        let mut svg = format!(r#"<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" fill="white" fill-rule="evenodd">"#);
        for (letter, strip) in letters().iter().zip(strips) {
            let path = Affine::translate((strip.left - strip.at.x0, -strip.at.y0)) * self.placed() * letter;
            // Writing to a string cannot fail.
            let _ = write!(svg, r#"<path d="{}"/>"#, path.to_svg());
        }
        svg + "</svg>"
    }
}

/// The quads of WORD (device pixels) in the linear colour INK over the mask
/// of where it rests, each letter ARRIVED that far: its opacity, and the
/// share of its rise it has made at SCALE.
pub(super) fn word_quads(word: Rect, ink: [f32; 3], arrived: [f32; 6], scale: f32) -> (Vec<GlyphVertex>, Rest) {
    let (whole, rest) = Rest::of(word);
    let strips = rest.strips();
    let (width, height) = Rest::size(&strips);
    let [r, g, b] = ink;
    let quads = strips.iter().zip(arrived).filter(|(_, arrived)| *arrived > 0.0).flat_map(|(strip, arrived)| {
        let at = strip.at + whole;
        let below = (1.0 - arrived) * LETTER_RISE * scale;
        let [x0, y0, x1, y1] = [at.x0, at.y0, at.x1, at.y1].map(px::narrow);
        let [u0, u1] = [strip.left, strip.left + at.width()].map(|u| px::narrow(u / f64::from(width)));
        let v1 = px::narrow(at.height() / f64::from(height));
        GlyphVertex::quad([x0, y0 + below, x1, y1 + below], [u0, 0.0, u1, v1], [r, g, b, arrived])
    }).collect();
    (quads, rest)
}

/// The words' masks, the last used first.
pub(super) type WordMasks = std::collections::VecDeque<(Rest, wgpu::BindGroup)>;

impl WgpuRenderer {
    /// The mask of the word at REST, kept or rasterized now; None where it
    /// has no extent.
    pub(super) fn word_mask(&mut self, rest: Rest) -> Option<wgpu::BindGroup> {
        let masks = &mut self.caches.word_masks;
        if let Some(mask) = masks.iter().position(|(held, _)| *held == rest).and_then(|index| masks.remove(index)) {
            let binding = mask.1.clone();
            masks.push_front(mask);
            return Some(binding);
        }
        let strips = rest.strips();
        let binding = self.rasterize_mask(&rest.svg(&strips))?;
        let masks = &mut self.caches.word_masks;
        masks.truncate(WORD_SLOTS - 1);
        masks.push_front((rest, binding.clone()));
        Some(binding)
    }

    /// Forget the words' masks: a landing went. Another still shown makes
    /// its own again.
    pub fn free_wordmarks(&mut self) {
        self.caches.word_masks.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A letter whose strip ran into the next one's, or whose quad showed
    /// less than its strip, would carry a piece of another or lose its edge.
    #[test]
    fn each_letter_is_drawn_from_a_strip_of_its_own() {
        for (x, height) in [(100.0, 55.0), (100.4, 68.75), (0.99, 109.3)] {
            let word = Rect::new(x, 40.3, height * 11.0, height);
            let (quads, rest) = word_quads(word, [1.0; 3], [1.0; 6], 1.0);
            let (whole, _) = Rest::of(word);
            let strips = rest.strips();
            let width = f64::from(Rest::size(&strips).0);
            let mut taken = 0.0;
            for ((quad, strip), letter) in quads.chunks_exact(6).zip(&strips).zip(letters()) {
                let ends = |of: fn(&GlyphVertex) -> f32| {
                    quad.iter().map(of).fold((f64::MAX, f64::MIN), |(a, b), v| (a.min(v.into()), b.max(v.into())))
                };
                let (u, x) = (ends(|v| v.tex_coords[0]), ends(|v| v.position[0]));
                assert!(u.0 * width >= taken - 1e-3, "{height}: a strip starts at {}, inside the one before", u.0 * width);
                assert!(((u.1 - u.0) * width - (x.1 - x.0)).abs() < 1e-3, "{height}: a pixel of the mask is not one of the screen");
                taken = u.1 * width;
                let ink = rest.placed().transform_rect_bbox(letter.bounding_box()) + whole;
                assert!(x.0 + PAD <= ink.x0 + 1e-3 && ink.x1 <= x.1 - PAD + 1e-3, "{height}: {ink:?} is cut at {x:?}");
                assert!(strip.at.height() <= f64::from(Rest::size(&strips).1));
            }
            assert!(quads.len() == 36 && taken <= width + 1e-3);
        }
    }

    /// Rasterizing a word costs a good part of a millisecond, so a landing
    /// that scrolls by fractions of a pixel must come to use what is kept.
    #[test]
    fn a_scrolling_word_needs_no_more_masks_than_are_kept() {
        let mut rests = Vec::new();
        for step in 0_u8..=250 {
            let (_, rest) = Rest::of(Rect::new(80.4, 300.0 - f32::from(step) * 0.037, 600.0, 55.0));
            if !rests.contains(&rest) { rests.push(rest); }
        }
        assert!(rests.len() < WORD_SLOTS, "{} masks, and one for a word beside it", rests.len());
    }

    /// A GPU whose textures are smaller than the decoder's largest raster
    /// gets a mask it can hold.
    #[test]
    fn a_mask_fits_the_devices_largest_texture() {
        let limits = wgpu::Limits { max_texture_dimension_2d: 2048, ..wgpu::Limits::downlevel_defaults() };
        let (device, queue) = crate::gpu_policy::test_gpu::device(&wgpu::DeviceDescriptor { required_limits: limits, ..Default::default() })
            .expect("GPU required");
        let mut renderer = WgpuRenderer::offscreen(device.into(), queue.into());
        assert_eq!(renderer.device.limits().max_texture_dimension_2d, 2048);
        assert!(renderer.word_mask(Rest { height: 450.0, offset: kurbo::Vec2::ZERO }).is_some());
    }
}
