//! A child process that ends with the test that started it.
use rustix::process::{Pid, Signal, getpgid, kill_process_group, test_kill_process_group};
use std::io;
use std::ops::{Deref, DerefMut};
use std::process::{Child, Command, Output};
use std::time::{Duration, Instant};

/// A child killed and waited for when dropped. Declared after the scratch
/// directory it works in, it is gone before that is removed, however the test
/// ends. A child started with `process_group(0)` takes its group with it: a
/// launch that waits for a world's builder has the builder in its own group
/// (`World::start_builder`). Holds the child until [`ReapedChild::wait_with_output`] takes it.
pub(crate) struct ReapedChild(Option<Child>);

impl ReapedChild {
    pub(crate) fn spawn(command: &mut Command) -> Self { Self(Some(command.spawn().unwrap())) }

    /// `Child::wait_with_output`, which takes the child.
    pub(crate) fn wait_with_output(mut self) -> io::Result<Output> { self.0.take().unwrap().wait_with_output() }
}

impl Deref for ReapedChild {
    type Target = Child;
    fn deref(&self) -> &Child { self.0.as_ref().unwrap() }
}

impl DerefMut for ReapedChild {
    fn deref_mut(&mut self) -> &mut Child { self.0.as_mut().unwrap() }
}

impl Drop for ReapedChild {
    fn drop(&mut self) {
        let Some(child) = &mut self.0 else { return };
        // Not reaped yet, so its pid is still its own.
        let group = matches!(child.try_wait(), Ok(None)).then(|| Pid::from_child(child))
            .filter(|&pid| getpgid(Some(pid)) == Ok(pid));
        if let Some(group) = group { let _ = kill_process_group(group, Signal::KILL); }
        let _ = child.kill();
        let _ = child.wait();
        if let Some(group) = group { emptied(group); }
    }
}

/// Wait until the killed GROUP has no process left, for at most ten seconds.
fn emptied(group: Pid) {
    let end = Instant::now() + Duration::from_secs(10);
    while test_kill_process_group(group).is_ok() && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(5));
    }
}
