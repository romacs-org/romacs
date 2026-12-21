//! Which CEF runtime the real-helper tests run on.
//!
//! `ROMACS_TEST_CEF` names a directory as `Runtime::at` takes it (on macOS
//! the distribution's `Release/`, which holds the framework). Set, it is
//! required: a directory without a runtime fails every test that needs one,
//! never skips. Unset, Linux tries `/usr/lib/cef` and skips without it;
//! macOS has no default and skips.

use std::io::Write;
use std::path::{Path, PathBuf};

use romacs_browser_proto::stage::Runtime;

/// The variable that names, and so requires, a runtime.
pub(crate) const VARIABLE: &str = "ROMACS_TEST_CEF";

/// Where a host's runtime is when the variable is unset.
#[cfg(target_os = "linux")]
const DEFAULT: Option<&str> = Some("/usr/lib/cef");
#[cfg(not(target_os = "linux"))]
const DEFAULT: Option<&str> = None;

/// What a test needing CEF does.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Choice {
    Run(PathBuf),
    Skip(String),
    Fail(String),
}

/// The choice for EXPLICIT (the variable's value, if set) and DEFAULT, where
/// HOLDS says whether a directory holds a runtime.
pub(crate) fn choose(explicit: Option<PathBuf>, default: Option<&Path>, holds: impl Fn(&Path) -> bool) -> Choice {
    match (explicit, default) {
        (Some(dir), _) if holds(&dir) => Choice::Run(dir),
        (Some(dir), _) => Choice::Fail(format!("{VARIABLE}={} holds no CEF runtime", dir.display())),
        (None, Some(dir)) if holds(dir) => Choice::Run(dir.to_path_buf()),
        (None, Some(dir)) => Choice::Skip(format!("no CEF at {}; set {VARIABLE} to require one", dir.display())),
        (None, None) => Choice::Skip(format!("no default CEF on this host; set {VARIABLE} to require one")),
    }
}

/// The runtime this run uses, or a visible skip; panics when one was
/// required and is not there.
pub(crate) fn cef() -> Option<Runtime> {
    let explicit = std::env::var_os(VARIABLE).map(PathBuf::from);
    match choose(explicit, DEFAULT.map(Path::new), |dir| Runtime::at(dir).is_some()) {
        Choice::Run(dir) => Runtime::at(&dir),
        Choice::Skip(reason) => {
            // Straight to stderr, which the test harness does not capture: a
            // skip must never read as a pass of the body.
            let _ = writeln!(std::io::stderr(), "skipped: {reason}");
            None
        }
        Choice::Fail(reason) => panic!("{reason}"),
    }
}

#[test]
fn a_named_runtime_is_required() {
    let (dir, other) = (PathBuf::from("/named"), Path::new("/default"));
    assert_eq!(choose(Some(dir.clone()), Some(other), |at| at == dir), Choice::Run(dir.clone()));
    assert!(matches!(choose(Some(dir.clone()), Some(other), |_| false), Choice::Fail(why) if why.contains(VARIABLE)));
    assert!(matches!(choose(Some(dir.clone()), Some(other), |at| at == other), Choice::Fail(_)), "never falls back to the default");
    assert!(matches!(choose(Some(PathBuf::new()), None, |_| false), Choice::Fail(_)), "set but empty still requires");
}

#[test]
fn an_unnamed_runtime_is_the_hosts_or_a_skip() {
    let default = Path::new("/usr/lib/cef");
    assert_eq!(choose(None, Some(default), |_| true), Choice::Run(default.to_path_buf()));
    assert!(matches!(choose(None, Some(default), |_| false), Choice::Skip(why) if why.contains("/usr/lib/cef")));
    assert!(matches!(choose(None, None, |_| true), Choice::Skip(why) if why.contains(VARIABLE)));
}
