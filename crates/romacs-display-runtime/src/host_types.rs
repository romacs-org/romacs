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
