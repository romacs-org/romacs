//! Native file watcher (V26): shared directory watches, basename
//! routing, rename pairing on a dedicated watcher thread, and synchronous
//! add/remove/valid on main.
//!
//! [`table::Table`] says what is watched. A backend holds the system resources
//! for it: `add` acquires what a new watch needs, `release` lets go of what the
//! table no longer asks of a directory and `watch_loop` reads events until told
//! to stop. An error from the loop means it can read no more, and
//! `worker::State::fail` stops every watch the same way on each system.
#[cfg(target_os = "linux")]
mod inotify;
#[cfg(target_os = "macos")]
mod kqueue;
#[cfg(any(test, target_os = "macos"))]
mod sample;
#[cfg(any(test, target_os = "macos"))]
mod snapshot;
mod worker;
pub(crate) mod table;

pub(crate) use worker::FileWatch;
pub(crate) use table::{Action, Client, Delivery, Spec, Target};
