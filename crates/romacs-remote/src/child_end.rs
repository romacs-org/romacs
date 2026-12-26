//! How a child process ended. Wire messages carry it as two optional
//! numbers; everything between their edges holds this instead.
use std::os::unix::process::ExitStatusExt;
use std::process::ExitStatus;

use romacs_keeper::spawn::Status;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ChildEnd {
    Code(i32),
    Signal(i32),
    /// It ended, and nobody can say how.
    Unknown,
}

impl ChildEnd {
    /// How a child in STATUS ended, or `None` while it has not.
    pub(crate) fn of(status: Status) -> Option<Self> {
        match status {
            Status::Exited(code) => Some(Self::Code(code)),
            Status::Signaled(signal) => Some(Self::Signal(signal)),
            Status::Running | Status::Stopped(_) | Status::Continued => None,
        }
    }

    /// From a message's exit code and signal. A code wins over a signal.
    pub(crate) fn from_wire(code: Option<i32>, signal: Option<i32>) -> Self {
        match (code, signal) {
            (Some(code), _) => Self::Code(code),
            (None, Some(signal)) => Self::Signal(signal),
            (None, None) => Self::Unknown,
        }
    }

    /// A message's exit code and signal.
    pub(crate) fn to_wire(self) -> (Option<i32>, Option<i32>) {
        match self {
            Self::Code(code) => (Some(code), None),
            Self::Signal(signal) => (None, Some(signal)),
            Self::Unknown => (None, None),
        }
    }

    /// The exit status with which a local stand-in for the child ends.
    pub(crate) fn exit_status(self) -> u8 {
        let status = match self {
            Self::Code(code) => code,
            Self::Signal(signal) => 128 + signal,
            Self::Unknown => 1,
        };
        u8::try_from(status & 0xff).unwrap_or(1)
    }
}

impl From<ExitStatus> for ChildEnd {
    fn from(status: ExitStatus) -> Self {
        Self::from_wire(status.code(), status.signal())
    }
}

#[cfg(test)]
mod tests {
    use super::ChildEnd;

    #[test]
    fn a_stand_in_ends_as_the_child_did() {
        for (code, signal, status) in [(Some(0), None, 0), (Some(3), None, 3), (None, Some(9), 137), (None, None, 1)] {
            let end = ChildEnd::from_wire(code, signal);
            assert_eq!((end.to_wire(), end.exit_status()), ((code, signal), status));
        }
    }
}
