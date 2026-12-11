//! The main process's quit wake: a pipe the host's input thread writes a
//! byte to when it counts a C-g for a busy evaluator
//! (`QuitSignal::interrupt`), which every quittable wait of the main VM
//! polls beside its own descriptors, as a worker's waits poll its isolate
//! wake pipe. The quit word's flags, not the bytes, say what happened.
//!
//! One pipe per process, not per signal: a `QuitSignal` goes into world
//! images, which hold no descriptor. A forked worker inherits it and never
//! polls it (its waits poll its own isolate wake pipe).
use rustix::pipe::PipeFlags;
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::sync::OnceLock;

/// The pipe's read and write ends, once made.
static PIPE: OnceLock<(OwnedFd, OwnedFd)> = OnceLock::new();

/// The read end of the quit wake pipe, made at the first ask; None when it
/// cannot be made, or in a world build, which makes no descriptor: a wait
/// then looks at the quit word in slices.
// HOST(acquisition, internal): a nonblocking pipe that never leaves the process
pub fn quit_wake_fd() -> Option<RawFd> {
    if let Some((read, _)) = PIPE.get() {
        return Some(read.as_raw_fd());
    }
    if super::record::capturing() {
        return None;
    }
    let made = rustix::pipe::pipe_with(PipeFlags::CLOEXEC | PipeFlags::NONBLOCK).ok()?;
    // A racing first ask's pair is dropped, closed: one pipe stays.
    let (read, _) = PIPE.get_or_init(|| made);
    Some(read.as_raw_fd())
}

/// Wake the main VM's quittable wait, if it polls the pipe: one byte,
/// never blocking the caller, the input thread. A full pipe already wakes
/// the wait, so EAGAIN is dropped.
// HOST(escape, internal): a byte to the process's own wake pipe
pub fn wake_quit_wait() {
    if let Some((_, write)) = PIPE.get() {
        let _ = rustix::io::write(write, &[0]);
    }
}

/// Empty the quit wake pipe: what woke a wait is in the quit word.
// HOST(take): empties the wake pipe: consumed host input
pub fn drain_quit_wake() {
    let Some((read, _)) = PIPE.get() else { return };
    let mut bytes = [0u8; 64];
    while rustix::io::read(read, &mut bytes).is_ok_and(|n| n > 0) {}
}
