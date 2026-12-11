//! A host's C-g wakes the main VM's quittable wait at once (romacs#344):
//! the press `QuitSignal::interrupt` counts writes a byte to the process's
//! quit wake pipe (`host::quit_wake_fd`), which `Vm::block` polls beside
//! its descriptors, as a worker's waits poll its isolate wake pipe. Without
//! it a press is seen only at the wait's next 40 ms slice.
use crate::Vm;
use std::os::fd::RawFd;

/// What woke a wait besides its descriptors (`Vm::wait_wake`).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Wake {
    /// A worker's interrupt or termination: the wait returns for its
    /// caller to look.
    Worker,
    /// A host's press, or a stale byte of one taken outside a wait: the
    /// wait looks at the quit word, which says whether to end.
    Quit,
}

impl Wake {
    /// This wake, its pipe emptied, so it does not wake the next wait.
    pub(crate) fn drained(self) -> Self {
        match self {
            Self::Worker => crate::host::drain_isolate_wake(),
            Self::Quit => crate::host::drain_quit_wake(),
        }
        self
    }
}

/// TAKEN, a press `QuitSignal::interrupt` counted, after waking the wait
/// it may end: never blocking the input thread that pressed.
pub(crate) fn wake_if_taken(taken: bool) -> bool {
    if taken { crate::host::wake_quit_wait(); }
    taken
}

impl Vm {
    /// The wake pipe a wait polls beside its descriptors: a worker's
    /// isolate wake, or, while a host shares the signal (SHARED), the main
    /// VM's quit wake. A forked worker inherits the quit wake and never
    /// polls it, so it drains no press of its spawner's.
    pub(crate) fn wait_wake(&self, shared: bool) -> Option<(RawFd, Wake)> {
        if let Some(fd) = self.worker_wake_fd() { return Some((fd, Wake::Worker)); }
        let main = shared && !self.isolate_has_parent();
        main.then(crate::host::quit_wake_fd).flatten().map(|fd| (fd, Wake::Quit))
    }
}
