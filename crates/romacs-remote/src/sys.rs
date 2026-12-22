//! The calls that differ between Linux and macOS, each Linux's beside its
//! macOS twin: a pipe made close-on-exec (and nonblocking) at once on
//! Linux, after it is made on macOS, the umask, and a mode's bits.
use std::io;
use std::os::fd::OwnedFd;
use std::sync::OnceLock;

/// A pipe whose ends are close-on-exec, and nonblocking if NONBLOCK.
#[cfg(target_os = "linux")]
pub(crate) fn pipe(nonblock: bool) -> io::Result<(OwnedFd, OwnedFd)> {
    use rustix::pipe::PipeFlags;
    let flags = if nonblock { PipeFlags::CLOEXEC | PipeFlags::NONBLOCK } else { PipeFlags::CLOEXEC };
    Ok(rustix::pipe::pipe_with(flags)?)
}

/// A pipe whose ends are close-on-exec, and nonblocking if NONBLOCK. macOS
/// has no `pipe2`, so a child forked by another thread in between may
/// inherit the ends.
#[cfg(target_os = "macos")]
pub(crate) fn pipe(nonblock: bool) -> io::Result<(OwnedFd, OwnedFd)> {
    let (read, write) = rustix::pipe::pipe()?;
    for end in [&read, &write] {
        rustix::io::fcntl_setfd(end, rustix::io::FdFlags::CLOEXEC)?;
        if nonblock { rustix::io::ioctl_fionbio(end, true)?; }
    }
    Ok((read, write))
}

/// This process's umask. Where the system does not tell it, it is read
/// once, by setting another and putting it back: a file that another
/// thread makes in between is private rather than exposed.
pub(crate) fn umask() -> u32 {
    static UMASK: OnceLock<u32> = OnceLock::new();
    told_umask().unwrap_or_else(|| {
        *UMASK.get_or_init(|| {
            let mask = rustix::process::umask(rustix::fs::Mode::from_raw_mode(0o077));
            rustix::process::umask(mask);
            mode_bits(mask)
        })
    })
}

/// The umask, as /proc tells it.
#[cfg(target_os = "linux")]
fn told_umask() -> Option<u32> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;
    let mask = status.lines().find_map(|line| line.strip_prefix("Umask:"))?;
    u32::from_str_radix(mask.trim(), 8).ok()
}

/// None: macOS has no /proc.
#[cfg(target_os = "macos")]
fn told_umask() -> Option<u32> { None }

/// MODE's bits.
#[cfg(target_os = "linux")]
fn mode_bits(mode: rustix::fs::Mode) -> u32 { mode.bits() }

/// MODE's bits, from macOS's 16-bit `mode_t`.
#[cfg(target_os = "macos")]
fn mode_bits(mode: rustix::fs::Mode) -> u32 { u32::from(mode.bits()) }
