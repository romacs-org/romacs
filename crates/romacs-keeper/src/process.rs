//! Whether a pid still names the process that was recorded under it.
//!
//! A pid is used again once its process is gone. The process's start tells
//! the two apart: whoever records a pid keeps [`start`] beside it, and
//! whoever reads the record asks [`alive`] with both.

/// PID's state letter, as `ps` gives it, and its start: on Linux in clock
/// ticks since boot, on macOS in microseconds since the epoch. `None` when
/// no process has that pid. Only a start read here compares with another.
#[must_use]
pub fn state(pid: u32) -> Option<(u8, u64)> { crate::sys::process_state(pid) }

/// When PID started, as [`state`] counts it.
#[must_use]
pub fn start(pid: u32) -> Option<u64> { state(pid).map(|(_, start)| start) }

/// Whether PID runs, neither a zombie nor dead, and is the process that
/// started at STARTED, when that was recorded.
#[must_use]
pub fn alive(pid: u32, started: Option<u64>) -> bool {
    state(pid).is_some_and(|(state, start)| !matches!(state, b'Z' | b'X') && started.is_none_or(|expected| start == expected))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pid_used_again_is_not_the_recorded_process() {
        let mut child = std::process::Command::new("sleep").arg("30").spawn().unwrap();
        let (pid, me) = (child.id(), std::process::id());
        let started = start(pid).unwrap();
        assert_eq!(start(pid), Some(started), "it stays");
        assert!(alive(pid, Some(started)) && alive(pid, None));
        assert!(!alive(pid, Some(started + 1)), "another process's record");
        assert!(alive(me, start(me)));
        child.kill().unwrap();
        while rustix::process::waitid(rustix::process::WaitId::Pid(rustix::process::Pid::from_child(&child)),
                                      rustix::process::WaitIdOptions::EXITED | rustix::process::WaitIdOptions::NOWAIT).is_err() {}
        assert!(!alive(pid, Some(started)) && !alive(pid, None), "a zombie is dead");
        child.wait().unwrap();
        assert!(!alive(pid, None) && !alive(999_999_999, None) && !alive(u32::MAX, None));
    }
}
