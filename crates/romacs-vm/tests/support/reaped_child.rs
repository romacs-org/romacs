//! A child process that ends with the test that started it.
use rustix::process::{Pid, Signal, WaitId, WaitIdOptions, kill_process_group, waitid};
use std::io::{self, Read};
use std::process::{Child, Command, ExitStatus, Output};
use std::time::{Duration, Instant};

/// A child killed and waited for when dropped. Declared after the scratch
/// directory it works in, it is gone before that is removed, however the test
/// ends. A child started with `process_group(0)` takes its group with it: a
/// launch that waits for a world's builder has the builder in its own group
/// (`World::start_builder`).
///
/// A test only looks at the child: reaped by [`end`] alone, it keeps its pid,
/// and so its group's, until nothing is left to signal.
pub(crate) struct ReapedChild(Option<Child>);

impl ReapedChild {
    pub(crate) fn spawn(command: &mut Command) -> Self { Self(Some(command.spawn().unwrap())) }

    /// `Child::wait_with_output`, which ends what the child left of its group.
    pub(crate) fn wait_with_output(mut self) -> io::Result<Output> {
        let child = self.0.as_mut().unwrap();
        let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
        let (stdout, stderr) = std::thread::scope(|scope| {
            let stderr = scope.spawn(|| drained(stderr));
            (drained(stdout), stderr.join().unwrap())
        });
        waitid(WaitId::Pid(Pid::from_child(child)), WaitIdOptions::EXITED | WaitIdOptions::NOWAIT)?;
        let status = end(self.0.take().unwrap())?;
        Ok(Output { status, stdout: stdout?, stderr: stderr? })
    }
}

impl std::ops::Deref for ReapedChild {
    type Target = Child;
    fn deref(&self) -> &Child { self.0.as_ref().unwrap() }
}

impl Drop for ReapedChild {
    fn drop(&mut self) {
        if let Some(child) = self.0.take() { let _ = end(child); }
    }
}

/// All that comes through PIPE, if there is one.
fn drained(pipe: Option<impl Read>) -> io::Result<Vec<u8>> {
    let mut all = vec![];
    pipe.map_or(Ok(0), |mut pipe| pipe.read_to_end(&mut all))?;
    Ok(all)
}

/// Kill CHILD, ended or not, with the group it leads, if any, and reap it once
/// the group's other processes are gone. Until then no other process or group
/// can have its pid.
fn end(mut child: Child) -> io::Result<ExitStatus> {
    let pid = Pid::from_child(&child);
    if kill_process_group(pid, Signal::KILL).is_ok() {
        let deadline = Instant::now() + Duration::from_secs(10);
        while runs_in_group(pid) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    let _ = child.kill();
    child.wait()
}

/// Whether a process of GROUP still runs, a zombie not counted, as /proc has
/// it; never where there is no /proc, as no test there starts a group.
fn runs_in_group(group: Pid) -> bool {
    let group = group.as_raw_nonzero().to_string();
    std::fs::read_dir("/proc").into_iter().flatten().flatten()
        .filter_map(|entry| std::fs::read_to_string(entry.path().join("stat")).ok())
        .any(|stat| {
            // PID (NAME) STATE PARENT GROUP, where NAME can hold anything.
            let mut fields = stat.rsplit_once(") ").map_or("", |(_, rest)| rest).split(' ');
            !matches!(fields.next(), Some("Z" | "X")) && fields.nth(1) == Some(&group)
        })
}
