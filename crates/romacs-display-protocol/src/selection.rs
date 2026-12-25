/// One of the desktop's selections: what one program offers and any other
/// may paste.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Selection {
    /// What was last copied or cut.
    Clipboard,
    /// What was last selected, which a middle click pastes.  macOS has none:
    /// there it is this session's own.
    Primary,
}
