//! The room between a window's rows (`line-spacing`).

/// The room every glyph of a window has above its ascent and below its
/// descent, in pixels. It is part of the glyph's metrics, so a row's
/// height, its baseline and its backgrounds have it like any other height.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct Spacing {
    pub above: u16,
    pub below: u16,
}

impl Spacing {
    #[must_use]
    pub fn total(self) -> u32 { u32::from(self.above) + u32::from(self.below) }

    /// The ascent and height of a glyph that rises RISE with its room. One
    /// without a height shows nowhere and has none.
    #[must_use]
    pub fn pad(self, (ascent, height): (f32, f32)) -> (f32, f32) {
        if height <= 0.0 { return (ascent, height); }
        (ascent + f32::from(self.above), height + romacs_display_protocol::px::of(self.total()))
    }

    /// The top and height of a cursor on a row, less the row's room.
    #[must_use]
    pub fn trim(self, (y, height): (f32, f32)) -> (f32, f32) {
        let rest = height - romacs_display_protocol::px::of(self.total());
        if rest <= 0.0 { (y, height) } else { (y + f32::from(self.above), rest) }
    }
}
