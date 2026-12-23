//! The server's systemd user unit, as a restart asks the user manager about
//! it: each question and order has a limit, as a manager that hangs must not
//! keep a session from coming back.
use super::{Answer, Silence, run, wait_until};
use std::time::{Duration, Instant};

/// What the user manager says of a unit's property.
#[derive(Debug, PartialEq)]
pub(super) enum Property {
    Is(String),
    /// No user manager, so no unit.
    NoManager,
    /// The manager did not answer in time: nothing is known of the unit.
    Unanswered,
}

/// How long the user manager has to answer for a unit's property.
const ANSWER: Duration = Duration::from_secs(10);
/// How long it has to stop a unit: longer than the 90 s after which it
/// kills one by default.
const STOP: Duration = Duration::from_secs(100);

/// `systemctl --user` with ARGS.
fn systemctl(args: &[&str]) -> std::process::Command {
    let mut command = romacs_vm::host::child("systemctl");
    command.arg("--user").args(args).stdin(std::process::Stdio::null());
    command
}

/// The server unit's PROPERTY.
fn property(server: &str, property: &str) -> Property {
    if !cfg!(target_os = "linux") { return Property::NoManager; }
    said(run(systemctl(&["show", "-p", property, "--value", &crate::client::unit(server)]), ANSWER))
}

/// The property in ANSWER, `systemctl show`'s: its first line.
pub(super) fn said(answer: Answer) -> Property {
    match answer {
        Ok((0, out)) => Property::Is(out.lines().next().unwrap_or_default().trim().to_owned()),
        Err(Silence::Late(_)) => Property::Unanswered,
        Ok(_) | Err(Silence::Failed(_)) => Property::NoManager,
    }
}

/// The main process of SERVER's unit, or None when none is known.
pub(super) fn main_pid(server: &str) -> Option<u32> {
    let Property::Is(pid) = property(server, "MainPID") else { return None };
    pid.parse().ok().filter(|&pid| pid != 0)
}

/// STATE, a server unit's `ActiveState`, says it is gone or inactive: a new
/// one can start.
pub(super) fn settled(state: &Property) -> bool {
    match state {
        Property::Is(state) => matches!(state.as_str(), "inactive" | "failed" | ""),
        Property::NoManager => true,
        Property::Unanswered => false,
    }
}

/// Wait for SERVER's unit to be `settled`; past the deadline the next start
/// is tried all the same.
pub(super) fn settle(server: &str) {
    wait_until(Instant::now() + Duration::from_secs(30), || settled(&property(server, "ActiveState")));
}

/// Stop SERVER's unit: TERM, then the manager's own KILL.
pub(super) fn stop(server: &str) {
    // Its process is looked at next, whatever the manager says.
    let _ = run(systemctl(&["stop", &crate::client::unit(server)]), STOP);
}
