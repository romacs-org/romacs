//! A synchronous layout can borrow live text or walk a frozen frame.
//! The caller owns cancellation policy and handles the stop after layout
//! releases its borrows. No probe belongs to a snapshot or cache key.
use std::cell::{Cell, RefCell};

/// Layout was interrupted. The host decides whether to raise a Lisp
/// escape or retry a pending redisplay.
pub const STOPPED: &str = "Layout interrupted";

struct Probe {
    due: Box<dyn Fn() -> bool>,
    stopped: Cell<bool>,
}

thread_local! {
    static CURRENT: RefCell<Option<Probe>> = const { RefCell::new(None) };
}

struct Restore(Option<Probe>);

impl Drop for Restore {
    fn drop(&mut self) {
        CURRENT.replace(self.0.take());
    }
}

/// Run BODY with a non-reentrant, non-consuming stop test on this thread.
/// Nested callers can install their own policy independently.
pub fn with_probe<T>(probe: impl Fn() -> bool + 'static, body: impl FnOnce() -> T) -> T {
    let next = Probe { due: Box::new(probe), stopped: Cell::new(false) };
    let _restore = Restore(CURRENT.replace(Some(next)));
    body()
}

/// # Errors
/// Returns [`STOPPED`] on the first positive test and the rest of this scope.
pub fn check() -> Result<(), String> {
    CURRENT.with_borrow(|current| {
        if let Some(probe) = current && (probe.stopped.get() || (probe.due)()) {
            probe.stopped.set(true);
            return Err(STOPPED.into());
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stop_is_sticky_and_local_to_the_call() {
        let once = Cell::new(true);
        with_probe(move || once.replace(false), || {
            assert_eq!(check().unwrap_err(), STOPPED);
            with_probe(|| false, || check().unwrap());
            assert_eq!(check().unwrap_err(), STOPPED);
        });
        check().unwrap();
    }
}
