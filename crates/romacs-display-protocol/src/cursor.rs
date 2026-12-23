//! Cursor visual style shared between layout and renderer.

/// Cursor visual style, carrying backend drawing dimensions.
///
/// Filled and hollow cursors use the owning slot rectangle as-is. Bar/Hbar
/// variants carry the thin dimension (width or height) for rendering within
/// that slot.
#[derive(Debug, Clone, Copy, PartialEq, serde::Serialize, serde::Deserialize)]
pub enum CursorStyle {
    /// Filled box cursor (covers entire character cell).
    FilledBox,
    /// Vertical bar cursor with specified render width in pixels.
    Bar(f32),
    /// Horizontal bar cursor with specified render height in pixels.
    Hbar(f32),
    /// Hollow box cursor.
    Hollow,
}

impl CursorStyle {
    /// Returns true if this is a hollow cursor.
    #[must_use]
    pub fn is_hollow(&self) -> bool {
        matches!(self, Self::Hollow)
    }
}
