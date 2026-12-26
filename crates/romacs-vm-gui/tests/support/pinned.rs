//! A process that is no child of the test's, held by a descriptor that names
//! it alone, whoever has its pid later.
use romacs_keeper::spawn::{Pidfd, signal};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::process::Signal;

/// Wait at most SECONDS until PROCESS has exited: whether it has.
pub(crate) fn exits(process: &Pidfd, seconds: i64) -> bool {
    let timeout = Timespec { tv_sec: seconds, tv_nsec: 0 };
    rustix::io::retry_on_intr(|| poll(&mut [PollFd::new(process.descriptor(), PollFlags::IN)], Some(&timeout)))
        .is_ok_and(|ready| ready > 0)
}

/// Kill PROCESS and wait until it is gone.
pub(crate) fn end(process: &Pidfd) {
    let _ = signal(process, None, Signal::KILL.as_raw());
    exits(process, 10);
}
