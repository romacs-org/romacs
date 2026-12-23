//! Background compiles: what fills the store ahead of use in an
//! interactive session (design note §4.8; lisp/session/romacs-precompile.el is
//! the switch). A host thread owns the work: the files loads read from
//! source for want of an artifact (`note_miss`), then the files compiled
//! loads used before, then every file of the installation's Lisp trees, as
//! GNU's `make` compiles its `.elc` files. It holds paths and strings
//! only, never the Lisp heap, and starts a compile only once the session
//! has been idle long enough (`note_idle`): one compile process at a time,
//! at the idle CPU and I/O priority, which it spawns, waits for and reaps
//! itself. The evaluator does no work for it and is never woken by it.
//!
//! The files a load missed are few, and compiled back to back. The rest is a
//! whole installation, minutes of a processor that nobody waits for: after
//! each such compile the worker rests [`REST`] times as long as it took, so
//! an idle session stays near idle, and a loaded machine gets longer rests.
use super::{BACKGROUND, Config, Configured, Path, PathBuf, compile_command, configured, host, lisp_files, store};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard, Once, OnceLock, PoisonError};
use std::time::Duration;

/// How many times as long as a compile took the worker rests after one no
/// load asked for: a tenth of one processor.
const REST: u32 = 9;

/// When the session's present idleness began, as nanoseconds after
/// `base()` plus one; 0 while it is not idle.
static IDLE: AtomicU64 = AtomicU64::new(0);
/// Whether the worker compiles: `start` and `stop`.
static ENABLED: AtomicBool = AtomicBool::new(false);
/// The idleness, in milliseconds, before a compile starts.
static DELAY_MS: AtomicU64 = AtomicU64::new(2000);
/// Files loaded from source for want of an artifact, oldest first, each
/// with the `load-path` of its load, and the set of them, so a file waits
/// once however often it misses.
static MISSES: Mutex<Option<Misses>> = Mutex::new(None);
#[derive(Default)]
struct Misses {
    queue: VecDeque<(PathBuf, Vec<String>)>,
    waiting: std::collections::HashSet<PathBuf>,
}

/// The files that wait. A panic while one was queued leaves the queue usable.
fn misses() -> MutexGuard<'static, Option<Misses>> {
    MISSES.lock().unwrap_or_else(PoisonError::into_inner)
}

fn base() -> std::time::Instant {
    static BASE: OnceLock<std::time::Instant> = OnceLock::new();
    *BASE.get_or_init(host::monotonic)
}

/// The session became idle at SINCE, or stopped being idle (None): one
/// store, whatever the worker does.
pub(crate) fn note_idle(since: Option<std::time::Instant>) {
    let value = since.map_or(0, |since| {
        let nanos = since.saturating_duration_since(base()).as_nanos();
        u64::try_from(nanos + 1).unwrap_or(u64::MAX)
    });
    IDLE.store(value, Ordering::Relaxed);
}

/// How long the session has been idle, if it is.
fn idleness() -> Option<Duration> {
    match IDLE.load(Ordering::Relaxed) {
        0 => None,
        value => Some(host::monotonic().saturating_duration_since(base() + Duration::from_nanos(value - 1))),
    }
}

/// PATH was loaded from source on `LOAD_PATH` for want of an artifact: the
/// worker compiles it first.
pub(super) fn note_miss(path: &Path, load_path: &[String]) {
    let mut misses = misses();
    let Misses { queue, waiting } = misses.get_or_insert_default();
    if waiting.insert(path.to_owned()) {
        queue.push_back((path.to_owned(), load_path.to_vec()));
    }
}

/// Compile in the background from now on, once the session has been idle
/// DELAY, with `LOAD_PATH` (the session's) for the files no load asked for.
/// The thread is started once per process; a later call only enables it.
pub(crate) fn start(load_path: Vec<String>, delay: Duration) {
    static STARTED: Once = Once::new();
    DELAY_MS.store(u64::try_from(delay.as_millis()).unwrap_or(u64::MAX), Ordering::Relaxed);
    ENABLED.store(true, Ordering::Relaxed);
    STARTED.call_once(|| {
        // HOST(pure): starts a thread of this process, no outside resource (rule 5)
        let _ = std::thread::Builder::new().name("romacs-precompile".into()).spawn(move || run(&load_path));
    });
}

/// Start no compile from now on; one running finishes.
pub(crate) fn stop() {
    ENABLED.store(false, Ordering::Relaxed);
}

/// What the worker does next.
#[derive(Debug, PartialEq)]
enum Turn {
    /// Compile the oldest miss, whatever rest is left.
    Miss,
    /// Take the next candidate.
    Candidate,
    /// Look again after this long.
    Wait(Duration),
}

/// The worker's next turn: a miss waits for no rest, and one that comes up
/// during a rest is seen within a second. With nothing to do it looks again
/// now and then, as a later load may miss.
fn turn(missed: bool, candidates: bool, rest: Duration) -> Turn {
    if missed {
        Turn::Miss
    } else if !candidates {
        Turn::Wait(Duration::from_secs(5))
    } else if rest.is_zero() {
        Turn::Candidate
    } else {
        Turn::Wait(rest.min(Duration::from_secs(1)))
    }
}

/// The worker: the misses, then the candidates (`turn`), each compiled
/// unless its key has an artifact already, a compile started only while
/// enabled and the session idle. It waits out a pause
/// (`Configured::after_compile`), and ends once no compile identity can be
/// had.
fn run(load_path: &[String]) {
    let Some(configured) = configured() else { return };
    let mut queue: VecDeque<PathBuf> = candidates(&configured.config).into();
    let mut rested = host::monotonic();
    while !configured.stopped() {
        let delay = Duration::from_millis(DELAY_MS.load(Ordering::Relaxed));
        let waited = idleness().filter(|idle| ENABLED.load(Ordering::Relaxed) && *idle >= delay && configured.may_compile());
        if waited.is_none() {
            std::thread::sleep(Duration::from_secs(1));
            continue;
        }
        let missed = misses().as_ref().is_some_and(|misses| !misses.queue.is_empty());
        match turn(missed, !queue.is_empty(), rested.saturating_duration_since(host::monotonic())) {
            // A miss is compiled whatever the store holds: the load found no
            // artifact whose inputs hold. A candidate only when its key has none.
            Turn::Miss => if let Some((path, searched)) = take_miss() {
                spawn_compile(configured, &path, &searched);
            },
            Turn::Candidate => if let Some(path) = queue.pop_front().filter(|path| !compiled(configured, path)) {
                let started = host::monotonic();
                spawn_compile(configured, &path, load_path);
                let ended = host::monotonic();
                rested = ended + ended.saturating_duration_since(started) * REST;
            },
            Turn::Wait(time) => std::thread::sleep(time),
        }
    }
}

/// The file that has waited longest for its compile, with its load's
/// `load-path`.
fn take_miss() -> Option<(PathBuf, Vec<String>)> {
    let mut misses = misses();
    let Misses { queue, waiting } = misses.as_mut()?;
    let next = queue.pop_front()?;
    waiting.remove(&next.0);
    Some(next)
}

/// The files compiled loads used before, most recent first, then every
/// file of the installation's Lisp trees.
fn candidates(config: &Config) -> Vec<PathBuf> {
    if config.compiler.is_empty() {
        return vec![];
    }
    store::maintain_use_log(&config.store);
    let mut files = store::history(&config.store);
    let mut seen: std::collections::HashSet<PathBuf> = files.iter().cloned().collect();
    for root in &config.runtime {
        files.extend(lisp_files(root).into_iter().filter(|p| seen.insert(p.clone())));
    }
    files
}

/// Whether PATH's key has an artifact, whatever its inputs: a load checks
/// them, and misses, if they changed.
fn compiled(configured: &Configured, path: &Path) -> bool {
    let config = &configured.config;
    let Some(identity) = configured.identity() else { return false };
    let Ok(digest) = store::source_digest(&config.store, path) else { return true };
    store::has_artifact(&config.store, &store::key(identity, config.root.as_deref(), path, &digest))
}

/// Compile PATH on `LOAD_PATH` in a compile process at the idle priority,
/// unless a pause or a missing compile identity holds compiles off, and
/// wait for it (`Configured::after_compile`). Its standard error goes to
/// the generation's compile log.
fn spawn_compile(configured: &Configured, path: &Path, load_path: &[String]) {
    if !configured.may_compile() {
        return;
    }
    let Some((program, args, mut environment)) = compile_command(configured, path, load_path) else { return };
    environment.push((BACKGROUND.into(), "1".into()));
    let stderr = super::compile_log(&configured.config.store);
    let Ok(mut command) = host::command(&program) else { return };
    command.args(args).env_clear().envs(environment)
        .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(stderr);
    // One wake when it ends; the compile process keeps its own deadline
    // and dies with this session (`PARENT`).
    // HOST(acquisition): starts the background compile's child
    if let Ok(mut child) = command.spawn() {
        // HOST(block): waits for the child to end
        let status = child.wait().ok();
        configured.after_compile(status);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_compile_no_load_asked_for_waits_out_a_rest() {
        let (none, rest) = (Duration::ZERO, Duration::from_millis(2700));
        assert_eq!(turn(true, true, rest), Turn::Miss);
        assert_eq!(turn(false, true, none), Turn::Candidate);
        assert_eq!(turn(false, true, rest), Turn::Wait(Duration::from_secs(1)), "a miss meanwhile is seen within a second");
        assert_eq!(turn(false, true, Duration::from_millis(300)), Turn::Wait(Duration::from_millis(300)));
        assert_eq!(turn(false, false, none), Turn::Wait(Duration::from_secs(5)));
    }
}
