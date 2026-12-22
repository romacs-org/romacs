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

/// This matcher runs unless `ROMACS_REGEX_BOUNDED=off`, which brings back
/// the others while both are present. `never`, `always` and `tiny` record
/// failures never, from the start, or from the start in a table too small
/// to keep them.
pub(crate) fn mode() -> Option<Recording> {
    // The crate's older tests are of the other matchers.
    #[cfg(test)]
    return MODE.with(std::cell::Cell::get);
    #[cfg(not(test))]
    {
        static ENV: std::sync::OnceLock<Option<Recording>> = std::sync::OnceLock::new();
        *ENV.get_or_init(|| match std::env::var("ROMACS_REGEX_BOUNDED").as_deref() {
            Ok("off") => None,
            Ok("never") => Some(Recording::Never),
            Ok("always") => Some(Recording::Always { limit: 16 << 20 }),
            Ok("tiny") => Some(Recording::Always { limit: 1 }),
            _ => Some(Recording::WhenBusy),
        })
    }
}
