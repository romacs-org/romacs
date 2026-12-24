//! What a frame is made of: the numbers and words of the theme's style.
use crate::Tail;

/// The material a frame's layers are drawn in, from its `romacs-style`
/// parameter (lisp/ui/romacs-chrome.el); the default is the `flat` style.
/// `LAYER_RADIUS` is the corners of a layer that names none, `BAND_RADIUS` of a
/// picker's selected row; SHADOW is a layer's (reach, drop, opacity), GLOW
/// its (reach, opacity), in pixels. SELECTION is the tail a list's selected
/// row leaves as it moves, none where it only jumps.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Style {
    pub layer_radius: f32,
    pub band_radius: f32,
    pub shadow: [f32; 3],
    pub glow: [f32; 2],
    pub selection: Option<Tail>,
}

impl Default for Style {
    fn default() -> Self {
        Style { layer_radius: 8.0, band_radius: 4.0, shadow: [18.0, 6.0, 0.55], glow: [14.0, 0.35], selection: Some(Tail::Soft) }
    }
}
