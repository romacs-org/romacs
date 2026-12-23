//! Observe native stop probes without timing a thread or signal.
use super::QuitSignal;
use std::cell::{Cell, RefCell};
use std::sync::Arc;

#[derive(Clone, Copy)]
struct Polls {
    count: usize,
    stops: Option<(usize, usize)>,
}

thread_local! {
    static POLLS: Cell<Option<Polls>> = const { Cell::new(None) };
    /// Pressed at the poll that stops ([`press`]).
    static PRESSED: RefCell<Option<Arc<QuitSignal>>> = const { RefCell::new(None) };
}

pub(crate) fn count<T>(stop_at: Option<usize>, walk: impl FnOnce() -> T) -> (T, usize) {
    count_with(stop_at.map(|first| (first, usize::MAX)), walk)
}

pub(crate) fn count_once<T>(at: usize, walk: impl FnOnce() -> T) -> (T, usize) {
    count_with(Some((at, at)), walk)
}

/// WALK with a C-g pressed on SIGNAL at poll AT, which its `native_poll` takes.
pub(crate) fn press<T>(signal: &Arc<QuitSignal>, at: usize, walk: impl FnOnce() -> T) -> (T, usize) {
    PRESSED.set(Some(signal.clone()));
    let measured = count_once(at, walk);
    PRESSED.set(None);
    measured
}

fn count_with<T>(stops: Option<(usize, usize)>, walk: impl FnOnce() -> T) -> (T, usize) {
    POLLS.with(|polls| {
        assert!(polls.get().is_none(), "nested query poll measurement");
        polls.set(Some(Polls { count: 0, stops }));
        let result = walk();
        let measured = polls.replace(None).expect("query poll measurement");
        (result, measured.count)
    })
}

/// Whether a walk's polls are counted here.
pub(super) fn counting() -> bool {
    POLLS.with(|polls| polls.get().is_some())
}

pub(super) fn record() -> Option<bool> {
    POLLS.with(|polls| {
        let mut current = polls.get()?;
        current.count += 1;
        polls.set(Some(current));
        let stop = current.stops.is_some_and(|(first, last)| (first..=last).contains(&current.count));
        if stop {
            PRESSED.with_borrow(|signal| signal.iter().for_each(|signal| assert!(signal.interrupt(), "a busy VM takes the press")));
        }
        Some(stop)
    })
}
