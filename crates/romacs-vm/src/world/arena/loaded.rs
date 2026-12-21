//! The objects the loader has mapped in this process, read where they are
//! mapped: the libraries loaded before the first allocation (`libraries`,
//! noted at the arena's start), any loaded one by name (`find_library`), and this
//! process's executable (`executable`). What the arena needs of them is
//! their identity (`Library::build_id`, `Library::constant_segments`) and
//! where they lie, never a copy.
#[cfg(target_os = "linux")]
mod elf;
#[cfg(target_os = "linux")]
use elf as platform;

#[cfg(any(test, target_os = "macos"))]
mod macho;
#[cfg(target_os = "macos")]
mod darwin;
#[cfg(target_os = "macos")]
use darwin as platform;

pub use platform::{Library, find_library, libraries};
pub(super) use platform::{executable, take_inventory};

/// Where this process's executable loaded: what a capture records.
#[must_use]
pub fn executable_base() -> usize {
    executable().map_or(0, |(base, _)| base)
}
