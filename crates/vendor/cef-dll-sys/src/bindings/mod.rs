#[cfg(target_os = "linux")]
mod linux_gnu;
#[cfg(target_os = "linux")]
pub use linux_gnu::*;

#[cfg(target_os = "macos")]
mod darwin;
#[cfg(target_os = "macos")]
pub use darwin::*;
