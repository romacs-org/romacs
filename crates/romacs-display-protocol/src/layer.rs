//! How a child frame shown as a Romacs layer looks: its corners and light.
//!
//! A layer is drawn whole, in place and opaque from its first frame. The
//! host's only motion for one is its glow rising to this look's opacity as
//! the layer appears (`render_thread/child_frames.rs` in
//! romacs-display-runtime).

/// How one child frame shown as a Romacs layer looks.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Layer {
    /// Its corners' radius in logical pixels; zero is square.
    pub radius: f32,
    /// The colour it glows in, outside its edge (graphics.md's "light,
    /// not chrome": a raised layer glows, it is not outlined).
    pub glow: Option<crate::Color>,
    /// How far its glow reaches, in logical pixels, and how opaque it is.
    pub glow_light: [f32; 2],
    /// The soft shadow it casts onto what lies beneath, when it casts one:
    /// its reach and drop in logical pixels, and its opacity.
    pub shadow: Option<[f32; 3]>,
    /// A 1px hairline round its edge in this colour, glowing or not (an
    /// error toast's, which must read apart from an ordinary one).
    pub outline: Option<crate::Color>,
    /// What it stands on, when it hides the page under it.
    pub ground: Option<Ground>,
}

/// A plate in the page's colour behind a layer's whole rectangle and past
/// its foot, so no text of the page shows round its corners or between it
/// and the page's end.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Ground {
    /// How far it goes below the layer, in logical pixels.
    pub below: f32,
    /// Whether the page's last device pixel is its pane's outline, which
    /// stays.
    pub outlined: bool,
    pub color: crate::Color,
}
