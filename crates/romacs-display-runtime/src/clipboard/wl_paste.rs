//! CLIPBOARD offers and image reads through `wl-paste`, for compositors
//! without `ext-data-control-v1` (Mutter, older wlroots and KDE).
//!
//! smithay-clipboard reads text only and never exposes the offer, and
//! Mutter offers no data-control protocol at all, so this compositor has no
//! native way to see an image offer from outside keyboard focus routing.
//! wl-clipboard handles that case itself (wlr-data-control where offered,
//! else a short-lived focused surface).  It runs as a program with an
//! argument vector, never through a shell, and every run is bounded by the
//! request's deadline and byte limit; a child still running past either is
//! killed and reaped.

use super::bounded_read::read_to_end_before;
use super::image::{ClipboardOffer, ImageRead, ImageRequest, Transfer};

use std::ffi::OsString;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

/// Ceiling on `--list-types` output; offers are a few dozen short names.
const MAX_TYPE_LIST_BYTES: usize = 64 << 10;

/// How often a child that closed its output is checked for exit.
const EXIT_POLL: Duration = Duration::from_millis(2);

/// The wl-paste invocation: a program and any leading arguments (tests run
/// a stand-in through them).
pub(super) struct WlPaste {
    command: Vec<OsString>,
}

impl WlPaste {
    pub(super) fn new() -> Self {
        Self::with_command(["wl-paste"])
    }

    pub(super) fn with_command<S: Into<OsString>>(command: impl IntoIterator<Item = S>) -> Self {
        Self {
            command: command.into_iter().map(Into::into).collect(),
        }
    }

    /// The MIME types the CLIPBOARD owner offers by DEADLINE, legacy text
    /// targets named as MIME; empty without an owner.
    pub(super) fn offer(&self, deadline: Instant) -> Result<ClipboardOffer, String> {
        Ok(ClipboardOffer::from_targets(&self.list_types(deadline)?))
    }

    /// REQUEST's image type from the CLIPBOARD owner, bounded by its limit
    /// and abandoned at DEADLINE.
    pub(super) fn read_image(
        &self,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        request.read_offered(self.list_types(deadline)?, |mime| {
            self.run(&["--no-newline", "--type", mime], request.limit(), deadline)
        })
    }

    /// The owner's offered names, raw; empty when wl-paste reports no owner
    /// (it exits non-zero for "nothing is copied").
    fn list_types(&self, deadline: Instant) -> Result<Vec<String>, String> {
        match self.run(&["--list-types"], MAX_TYPE_LIST_BYTES, deadline)? {
            Transfer::Complete(bytes) => Ok(parse_types(&bytes)),
            Transfer::Refused => Ok(Vec::new()),
            Transfer::TooLarge => Err(format!(
                "wl-paste type list exceeds {MAX_TYPE_LIST_BYTES} bytes"
            )),
        }
    }

    /// What wl-paste ARGS printed, at most LIMIT bytes by DEADLINE; a
    /// non-zero exit is its refusal.
    fn run(&self, args: &[&str], limit: usize, deadline: Instant) -> Result<Transfer, String> {
        let (program, prefix) = self.command.split_first().ok_or("wl-paste: no program")?;
        let child = Command::new(program)
            .args(prefix)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|err| format!("wl-paste: {err}"))?;
        let mut child = Reaped(child);
        let mut stdout = child.0.stdout.take().ok_or("wl-paste: no output pipe")?;
        let Some(bytes) = read_to_end_before(&mut stdout, deadline, limit)? else {
            return Ok(Transfer::TooLarge);
        };
        drop(stdout);
        let status = child.wait_before(deadline)?;
        // A non-zero exit is wl-paste's answer (no owner, type gone); death
        // by a signal is not an answer about the clipboard at all.
        if status.code().is_none() {
            return Err(format!("wl-paste: {status}"));
        }
        Ok(if status.success() {
            Transfer::Complete(bytes)
        } else {
            Transfer::Refused
        })
    }
}

/// `--list-types` output: one name per line.
fn parse_types(bytes: &[u8]) -> Vec<String> {
    String::from_utf8_lossy(bytes)
        .lines()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .map(str::to_owned)
        .collect()
}

/// A child that is killed and reaped on drop unless it already exited.
struct Reaped(Child);

impl Reaped {
    /// The exit status by DEADLINE; past it, the child is killed on drop.
    fn wait_before(&mut self, deadline: Instant) -> Result<ExitStatus, String> {
        loop {
            if let Some(status) = self
                .0
                .try_wait()
                .map_err(|err| format!("wl-paste: {err}"))?
            {
                return Ok(status);
            }
            // CLOCK: the request's own deadline bounds a child that closed
            // its output but has not exited.
            if Instant::now() >= deadline {
                return Err("wl-paste did not exit before the deadline".to_owned());
            }
            std::thread::sleep(EXIT_POLL);
        }
    }
}

impl Drop for Reaped {
    fn drop(&mut self) {
        // Child remembers a completed wait, so kill and wait are harmless then.
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[cfg(test)]
#[path = "tests/wl_paste_test.rs"]
mod tests;
