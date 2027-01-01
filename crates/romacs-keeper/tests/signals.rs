//! Numeric signals through an exit watch, a pidfd, and a signed group id.
use romacs_keeper::process::{PidfdTarget, pidfd_send_signal};
use romacs_keeper::spawn::{Pidfd, signal};
use std::os::fd::AsFd;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::{Child, Command, Stdio};

struct Reader(Child);

impl Reader {
    fn in_group(group: i32) -> Self {
        Self(Command::new("cat").stdin(Stdio::piped()).process_group(group).spawn().unwrap())
    }

    fn await_exit(&self) {
        use rustix::event::{PollFd, PollFlags, Timespec};
        let watch = Pidfd::open(self.0.id().cast_signed()).unwrap();
        let mut poll = [PollFd::new(&watch, PollFlags::IN)];
        assert_eq!(rustix::event::poll(&mut poll, Some(&Timespec { tv_sec: 5, tv_nsec: 0 })).unwrap(), 1);
    }

    fn died_from(&mut self, number: i32) {
        self.await_exit();
        assert_eq!(self.0.wait().unwrap().signal(), Some(number));
    }
}

impl Drop for Reader {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn numeric_signals_distinguish_the_leader_and_its_group() {
    let mut leader = Reader::in_group(0);
    let pid = leader.0.id().cast_signed();
    let mut member = Reader::in_group(pid);
    let watch = Pidfd::open(pid).unwrap();
    for target in [None, Some(pid)] {
        signal(&watch, target, 0).unwrap();
        assert_eq!(signal(&watch, target, i32::MAX).unwrap_err().raw_os_error(), Some(libc::EINVAL));
    }
    // 0, 1 and a negative leader would reach processes outside the group.
    for leader in [-pid, 0, 1] {
        assert_eq!(signal(&watch, Some(leader), 0).unwrap_err().kind(), std::io::ErrorKind::InvalidInput);
    }
    // Realtime signals have no name, so both sends go by number.
    #[cfg(target_os = "linux")]
    let (alone, together) = (libc::SIGRTMIN(), libc::SIGRTMIN() + 1);
    #[cfg(target_os = "macos")]
    let (alone, together) = (libc::SIGTERM, libc::SIGUSR1);
    signal(&watch, None, alone).unwrap();
    leader.await_exit();
    assert!(member.0.try_wait().unwrap().is_none());
    // The leader remains unreaped while its pid still names the group.
    signal(&watch, Some(pid), together).unwrap();
    member.died_from(together);
    assert_eq!(leader.0.wait().unwrap().signal(), Some(alone));
    assert_eq!(signal(&watch, None, 0).unwrap_err().raw_os_error(), Some(libc::ESRCH));
}

/// Whether the running Linux predates 6.9, the first to signal a group
/// through a pidfd. A release that cannot be read counts as new.
fn kernel_before_group_signals() -> bool {
    let name = rustix::system::uname();
    let release = name.release().to_string_lossy();
    let mut numbers = release.split(|c: char| !c.is_ascii_digit()).map(str::parse::<u32>);
    matches!((numbers.next(), numbers.next()), (Some(Ok(major)), Some(Ok(minor))) if (major, minor) < (6, 9))
}

#[test]
fn a_pidfd_group_signal_reaches_both_children_where_supported() {
    let mut leader = Reader::in_group(0);
    let pid = leader.0.id().cast_signed();
    let mut member = Reader::in_group(pid);
    let watch = Pidfd::open(pid).unwrap();
    let sent = pidfd_send_signal(watch.as_fd(), libc::SIGTERM, PidfdTarget::Group);
    if cfg!(target_os = "macos") {
        assert_eq!(sent.unwrap_err().raw_os_error(), Some(libc::ENOSYS));
        return;
    }
    match sent {
        Err(error) if error.raw_os_error() == Some(libc::EINVAL) && kernel_before_group_signals() => {
            pidfd_send_signal(watch.as_fd(), libc::SIGTERM, PidfdTarget::Process).unwrap();
            assert!(member.0.try_wait().unwrap().is_none());
        }
        result => {
            result.unwrap();
            member.died_from(libc::SIGTERM);
        }
    }
    leader.died_from(libc::SIGTERM);
}
