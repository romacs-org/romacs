//! Owned native transport payloads, independent of evaluator values.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrontendKey {
    Character(char),
    /// A character of a layout that writes no Latin, TYPED, and the letter
    /// the same key has on a Latin one, which a shortcut may mean.
    Foreign { typed: char, latin: char },
    Keysym(u32),
    /// An event the platform sends that no key makes, by the name the
    /// keymaps bind: `ns-power-off`, macOS's request to quit
    /// (`crate::app_quit`).
    Event(&'static str),
}

/// Carry an opened document across the display and VM queues.
#[must_use]
pub fn document_edition(edition: romacs_documents::edition::Edition) -> std::sync::Arc<romacs_display_protocol::document::EditionHandle> {
    romacs_display_protocol::document::EditionHandle::new(
        edition.id().0, edition.file().to_string_lossy().into_owned(), edition.identity().into(), edition.is_private(), edition,
    )
}
