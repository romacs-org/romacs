//! The bounded matcher: see `run`.

pub(crate) mod class;
mod memo;
pub(crate) mod parse;
pub(crate) mod program;
pub(crate) mod run;

use run::Recording;

#[cfg(test)]
thread_local! {
    pub(crate) static MODE: std::cell::Cell<Option<Recording>> = const { std::cell::Cell::new(None) };
}

/// `ROMACS_REGEX_BOUNDED`: `on`, `never`, `always` or `tiny` runs this
/// matcher in place of the others, recording failures when busy, never,
/// from the start, or from the start in a table too small to keep them.
pub(crate) fn mode() -> Option<Recording> {
    #[cfg(test)]
    if let Some(mode) = MODE.with(std::cell::Cell::get) { return Some(mode); }
    static ENV: std::sync::OnceLock<Option<Recording>> = std::sync::OnceLock::new();
    *ENV.get_or_init(|| match std::env::var("ROMACS_REGEX_BOUNDED").ok()?.as_str() {
        "on" => Some(Recording::WhenBusy),
        "never" => Some(Recording::Never),
        "always" => Some(Recording::Always { limit: 16 << 20 }),
        "tiny" => Some(Recording::Always { limit: 1 }),
        _ => None,
    })
}
