//! The process table for `list-system-processes` and `process-attributes`:
//! /proc on Linux, the kernel's process records on macOS. As in sysdep.c,
//! each system's branch says which attributes it has and in what order, and
//! gives each as native data; `prims/system_process.rs` makes the Lisp
//! values of both.
#[cfg(target_os = "macos")]
mod darwin;
#[cfg(target_os = "linux")]
mod linux;

#[cfg(target_os = "macos")]
pub use darwin::{process_arguments, process_ids, process_state};
#[cfg(target_os = "macos")]
pub(crate) use darwin::process_attributes;
#[cfg(target_os = "linux")]
pub use linux::process_ids;
#[cfg(target_os = "linux")]
pub(crate) use linux::process_attributes;

/// A process attribute's value, by the Lisp value GNU makes of it.
#[derive(Debug, PartialEq)]
pub(crate) enum Attribute {
    /// `INT_TO_INTEGER`: a fixnum, or a bignum past one.
    Integer(i128),
    Float(f64),
    /// A time of TICKS / HZ seconds.
    Time { ticks: i128, hz: i64 },
    /// `build_string`'s: a name in the host's own bytes.
    Text(Vec<u8>),
    /// Bytes in the locale's coding system.
    Locale(Vec<u8>),
}

/// A process's attributes by name, in the order GNU conses them.
pub(crate) type Attributes = Vec<(&'static str, Attribute)>;

fn integer(n: impl Into<i128>) -> Attribute { Attribute::Integer(n.into()) }

/// The user and group ids that own a process, and the names they have.
fn owner_attributes(uid: u32, gid: u32) -> Attributes {
    let mut attrs = vec![("euid", integer(uid))];
    attrs.extend(super::user_by_uid(uid, 16384).ok().and_then(|p| p.name).map(|name| ("user", Attribute::Text(name))));
    attrs.push(("egid", integer(gid)));
    attrs.extend(super::group_by_gid(gid, 16384).ok().map(|name| ("group", Attribute::Text(name))));
    attrs
}

/// GNU sysdep.c converts the native counters to double before computing
/// pcpu and pmem. Keep that rounding order, even for large counters.
#[expect(clippy::cast_precision_loss, reason = "process percentages use double-precision samples of native counters")]
fn counter(n: impl Into<i128>) -> f64 {
    n.into() as f64
}
