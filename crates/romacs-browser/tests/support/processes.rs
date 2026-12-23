//! The helper's processes, as the host shows them: whether its group still
//! has any, and whether its renderers are sandboxed.

use std::process::Command;

use super::session::SPAWN;

/// Whether any process of process group GROUP lives (or is unreaped).
pub(crate) fn group_alive(group: u32) -> bool {
    let pid = rustix::process::Pid::from_raw(i32::try_from(group).expect("a pid")).expect("a positive pid");
    rustix::process::test_kill_process_group(pid) != Err(rustix::io::Errno::SRCH)
}

/// `ps`'s listing of every process: pid, process group, command line.
fn listing() -> String {
    // Spawned under the lock: a child forked while a helper is being staged
    // makes that helper's exec fail.
    let _guard = SPAWN.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let output = Command::new("ps").args(["-axo", "pid=,pgid=,command="]).output().expect("run ps");
    String::from_utf8_lossy(&output.stdout).into_owned()
}

/// The (pid, command line) of each process of group GROUP in LISTING.
fn in_group(listing: &str, group: u32) -> Vec<(u32, &str)> {
    listing
        .lines()
        .filter_map(|line| {
            let (pid, rest) = line.trim_start().split_once(char::is_whitespace)?;
            let (leader, command) = rest.trim_start().split_once(char::is_whitespace).unwrap_or((rest.trim_start(), ""));
            (leader.parse::<u32>().ok()? == group).then_some((pid.parse().ok()?, command.trim()))
        })
        .collect()
}

/// The renderers among the processes of group GROUP in LISTING.
fn renderers(listing: &str, group: u32) -> Vec<u32> {
    in_group(listing, group).into_iter().filter(|(_, command)| command.split_whitespace().any(|arg| arg == "--type=renderer")).map(|(pid, _)| pid).collect()
}

/// The CPU seconds used so far by the GPU process of the helper whose
/// process group is GROUP, and by the whole group.
#[cfg(target_os = "linux")]
pub(crate) fn cpu(group: u32) -> (f64, f64) {
    let times: Vec<(bool, f64)> = linux::group(group).into_iter().filter_map(|pid| Some((linux::composites(pid), linux::cpu_seconds(pid)?))).collect();
    assert_eq!(times.iter().filter(|(gpu, _)| *gpu).count(), 1, "one GPU process in group {group}: {}", leftovers(group));
    (times.iter().filter(|(gpu, _)| *gpu).map(|(_, time)| time).sum(), times.iter().map(|(_, time)| time).sum())
}

/// What is left of group GROUP, one process a line, for a failure message.
pub(crate) fn leftovers(group: u32) -> String {
    in_group(&listing(), group).iter().map(|(pid, command)| [pid.to_string(), " ".into(), (*command).to_owned(), "\n".into()].concat()).collect()
}

/// The renderers of the helper whose process group is GROUP, each with
/// whether it is sandboxed and the evidence.
#[cfg(target_os = "linux")]
pub(crate) fn sandboxed_renderers(group: u32) -> Vec<(u32, bool, String)> {
    linux::sandbox_report(group, group)
}

/// The renderers of the helper whose process group is GROUP, each with
/// whether Seatbelt confines it.
#[cfg(target_os = "macos")]
pub(crate) fn sandboxed_renderers(group: u32) -> Vec<(u32, bool, String)> {
    renderers(&listing(), group)
        .into_iter()
        .map(|pid| {
            let checked = macos::sandboxed(pid);
            (pid, checked == 1, format!("sandbox_check {checked}"))
        })
        .collect()
}

#[cfg(target_os = "macos")]
mod macos {
    use std::ffi::{c_char, c_int};

    // UNSAFE(no safe binding for sandbox_check in the workspace)
    // SAFETY: the signature matches the Darwin sandbox.h variadic declaration.
    unsafe extern "C" {
        /// `libsystem_sandbox`'s query: with no operation, 1 when PID runs
        /// under a sandbox profile, 0 when not, -1 when it cannot say.
        fn sandbox_check(pid: c_int, operation: *const c_char, filter: c_int, ...) -> c_int;
    }

    /// `sandbox_check(PID, NULL, SANDBOX_FILTER_NONE)`.
    pub(super) fn sandboxed(pid: u32) -> c_int {
        let Ok(pid) = c_int::try_from(pid) else { return -1 };
        // SAFETY: UNSAFE(no crate in the lock wraps libsystem_sandbox)
        // A null operation with SANDBOX_FILTER_NONE (0) takes no further
        // arguments and reads nothing from this process.
        unsafe { sandbox_check(pid, std::ptr::null(), 0) }
    }
}

#[cfg(target_os = "linux")]
mod linux {
    /// The kernel's `USER_HZ`, the unit of a process's times in `/proc`.
    const TICKS: f64 = 100.0;

    /// Whether PID is Chromium's GPU process: the one with its compositor's
    /// thread. A zygote forks it, whose command line it keeps.
    pub(super) fn composites(pid: u32) -> bool {
        std::fs::read_dir(format!("/proc/{pid}/task")).into_iter().flatten().flatten()
            .any(|task| std::fs::read_to_string(task.path().join("comm")).is_ok_and(|name| name.starts_with("VizCompositor")))
    }

    /// The user and system CPU seconds of process PID, if it lives.
    pub(super) fn cpu_seconds(pid: u32) -> Option<f64> {
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        // pid (comm) state ppid ... utime stime: comm may hold spaces, and
        // the times are the 12th and 13th after it.
        let ticks = stat[stat.rfind(')')? + 2..].split(' ').skip(11).take(2).map(str::parse::<f64>).sum::<Result<f64, _>>().ok()?;
        Some(ticks / TICKS)
    }

    /// The processes of process group GROUP still alive.
    pub(super) fn group(group: u32) -> Vec<u32> {
        let Ok(entries) = std::fs::read_dir("/proc") else { return Vec::new() };
        entries
            .filter_map(|entry| entry.ok()?.file_name().to_str()?.parse::<u32>().ok())
            .filter(|pid| {
                std::fs::read_to_string(format!("/proc/{pid}/stat")).ok().and_then(|stat| {
                    // pid (comm) state ppid pgrp ...: comm may hold spaces.
                    let rest = &stat[stat.rfind(')')? + 2..];
                    rest.split(' ').nth(2)?.parse::<u32>().ok()
                }) == Some(group)
            })
            .collect()
    }

    /// The sandboxed processes of process group GROUP, whose browser process is
    /// BROWSER: each forked inside the sandbox's user namespace (not the
    /// browser's) into a pid namespace of its own, as the sandboxed zygote forks
    /// each renderer; the zygote itself, which made the namespace, is not one. Sandboxed means seccomp's filter mode, no new
    /// privileges, and a network namespace of its own.
    pub(super) fn sandbox_report(group_id: u32, browser: u32) -> Vec<(u32, bool, String)> {
        let ns = |pid: u32, name: &str| std::fs::read_link(format!("/proc/{pid}/ns/{name}")).map(|link| link.display().to_string()).unwrap_or_default();
        let field = |status: &str, name: &str| status.lines().find_map(|line| line.strip_prefix(name)).map_or("?", str::trim).to_owned();
        group(group_id)
            .into_iter()
            .filter_map(|pid| {
                let status = std::fs::read_to_string(format!("/proc/{pid}/status")).ok()?;
                let parent = field(&status, "PPid:").parse::<u32>().ok()?;
                let renderer = ns(pid, "user") != ns(browser, "user") && ns(pid, "user") == ns(parent, "user") && ns(pid, "pid") != ns(parent, "pid");
                renderer.then(|| {
                    let (seccomp, no_new_privs) = (field(&status, "Seccomp:"), field(&status, "NoNewPrivs:"));
                    let own_net = ns(pid, "net") != ns(browser, "net");
                    let sandboxed = seccomp == "2" && no_new_privs == "1" && own_net;
                    (pid, sandboxed, format!("Seccomp {seccomp}, NoNewPrivs {no_new_privs}, own user and pid namespaces, own net namespace: {own_net}"))
                })
            })
            .collect()
    }
}

#[test]
fn renderers_are_found_by_group_and_type() {
    let listing = "  101   101 /stage/romacs-browser --control-fd 3\n\
                   102   101 /stage/romacs-browser Helper (Renderer).app/Contents/MacOS/x --type=renderer --lang=en\n\
                   103   101 /stage/romacs-browser Helper (GPU).app/Contents/MacOS/x --type=gpu-process\n\
                   104   999 /other --type=renderer\n\
                   105   101\n\
                   garbage line\n";
    assert_eq!(renderers(listing, 101), vec![102]);
    assert_eq!(in_group(listing, 101).iter().map(|(pid, _)| *pid).collect::<Vec<_>>(), vec![101, 102, 103, 105]);
    assert!(renderers(listing, 7).is_empty());
}

#[test]
fn a_group_without_processes_is_not_alive() {
    use std::os::unix::process::CommandExt;
    let own = rustix::process::Pid::as_raw(Some(rustix::process::getpgrp()));
    assert!(group_alive(own.unsigned_abs()), "this test's own group");
    let mut child = {
        let _guard = SPAWN.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        Command::new("true").process_group(0).spawn().expect("spawn true")
    };
    let id = child.id();
    child.wait().expect("reap");
    assert!(!group_alive(id), "a reaped child's group");
}

#[test]
fn ps_lists_this_test_in_its_group() {
    let own = rustix::process::Pid::as_raw(Some(rustix::process::getpgrp())).unsigned_abs();
    let listed = listing();
    let found = in_group(&listed, own);
    assert!(found.iter().any(|(pid, _)| *pid == std::process::id()), "this process in group {own}: {found:?}");
}
