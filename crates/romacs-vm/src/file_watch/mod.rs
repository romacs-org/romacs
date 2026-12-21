//! Native file watcher (V26): shared directory watches, basename
//! routing, rename pairing on a dedicated watcher thread, and synchronous
//! add/remove/valid on main.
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
