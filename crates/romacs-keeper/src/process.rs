//! Whether a pid still names the process that was recorded under it, and
//! this process's own descriptor limit.
//!
//! A pid is used again once its process is gone. The process's start tells
//! the two apart: whoever records a pid keeps [`start`] beside it, and
//! whoever reads the record asks [`alive`] with both.

pub use crate::sys::{PidfdTarget, kill, pidfd_send_signal};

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

/// Raise this process's soft descriptor limit to its hard one, but to
/// MOST at most. Its children inherit the result. Never lowers it.
pub fn raise_descriptor_limit(most: Option<u64>) {
    use rustix::process::{getrlimit, setrlimit, Resource};
    let mut limit = getrlimit(Resource::Nofile);
    let raised = raised_limit(limit.current, limit.maximum, most);
    if raised != limit.current {
        limit.current = raised;
        let _ = setrlimit(Resource::Nofile, limit);
    }
}

/// The soft limit to set for SOFT under HARD and MOST; `None` is no limit.
fn raised_limit(soft: Option<u64>, hard: Option<u64>, most: Option<u64>) -> Option<u64> {
    let wanted = match (hard, most) {
        (Some(hard), Some(most)) => Some(hard.min(most)),
        (hard, most) => hard.or(most),
    };
    match (soft, wanted) {
        (Some(soft), Some(wanted)) => Some(soft.max(wanted)),
        _ => soft.and(wanted),
    }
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

    #[test]
    fn the_soft_limit_rises_to_the_hard_one_or_the_most_and_never_falls() {
        assert_eq!(raised_limit(Some(256), None, Some(10_240)), Some(10_240));
        assert_eq!(raised_limit(Some(256), Some(1024), Some(10_240)), Some(1024));
        assert_eq!(raised_limit(Some(50_000), Some(60_000), Some(10_240)), Some(50_000));
        assert_eq!(raised_limit(None, None, Some(10_240)), None);
        assert_eq!(raised_limit(Some(1024), Some(524_288), None), Some(524_288));
        assert_eq!(raised_limit(Some(1024), None, None), None);
    }
}
