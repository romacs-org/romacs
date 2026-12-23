//! A deadline on one call the host admits (quit.rs `DEADLINE') (an agent's evaluation): out of
//! band, as the host's C-g, since a Lisp timer cannot reach a CPU loop.
//! One thread waits for the armed deadline; at expiry it marks the shared
//! word (`DEADLINE') with the call's generation recorded, whatever the
//! evaluator's state. The evaluator takes it at a safepoint while busy, as
//! a quit, only while that generation is still the current call: a call
//! that ended first (`disarm') retired its generation, so its deadline can
//! never reach a later command. A deadline that passes while the call waits
//! for input is kept until the call runs again. Cooperative like C-g:
//! `inhibit-quit', a long primitive or a compile defer it.
use crate::QuitSignal;
use std::io;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

/// The current call's generation, 0 for none, and the one whose
/// deadline passed.
static CURRENT: AtomicU64 = AtomicU64::new(0);
static EXPIRED: AtomicU64 = AtomicU64::new(0);

struct Armed { generation: u64, at: Instant, signal: Arc<QuitSignal> }
struct Alarm { armed: Option<Armed>, running: bool }

/// The armed deadline, and whether the thread that waits for it runs.
static ALARM: Mutex<Alarm> = Mutex::new(Alarm { armed: None, running: false });
static CHANGED: Condvar = Condvar::new();

fn alarm() -> MutexGuard<'static, Alarm> {
    ALARM.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Starts the waiting thread: `start_waiter`, or a test's.
type Start = fn() -> io::Result<()>;

fn start_waiter() -> io::Result<()> {
    std::thread::Builder::new().name("call-deadline".into()).spawn(wait).map(drop)
}

fn wait() {
    let mut alarm = alarm();
    loop {
        alarm = match alarm.armed.as_ref().map(|a| a.at.saturating_duration_since(Instant::now())) {
            None => CHANGED.wait(alarm).unwrap_or_else(PoisonError::into_inner),
            Some(left) if left > Duration::ZERO => CHANGED.wait_timeout(alarm, left).unwrap_or_else(PoisonError::into_inner).0,
            Some(_) => {
                if let Some(Armed { generation, signal, .. }) = alarm.armed.take() {
                    EXPIRED.store(generation, Ordering::Release);
                    signal.set_deadline(true);
                }
                alarm
            }
        };
    }
}

/// Call GENERATION (nonzero) starts with BUDGET before its quit.
///
/// # Errors
/// The waiting thread could not start: the call has no deadline.
// HOST(logged-inverse): the agent call's deadline: arming logs the previous pair, replay
// re-arms it; its waiter thread is in-process (rule 5)
pub fn arm(signal: Arc<QuitSignal>, generation: u64, budget: Duration) -> io::Result<()> {
    arm_with(signal, generation, budget, start_waiter)
}

fn arm_with(signal: Arc<QuitSignal>, generation: u64, budget: Duration, start: Start) -> io::Result<()> {
    {
        let mut alarm = alarm();
        if !alarm.running {
            start()?;
            alarm.running = true;
        }
    }
    set(Armed { generation, at: Instant::now() + budget, signal });
    Ok(())
}

fn set(armed: Armed) {
    CURRENT.store(armed.generation, Ordering::Release);
    alarm().armed = Some(armed);
    CHANGED.notify_one();
}

/// The call ended: its deadline, passed or not, reaches nothing more.
// HOST(logged-inverse): the agent call's deadline: arming logs the previous pair, replay
// re-arms it (L1 §2.3)
pub fn disarm(signal: &QuitSignal) {
    CURRENT.store(0, Ordering::Release);
    alarm().armed = None;
    CHANGED.notify_one();
    signal.set_deadline(false);
}

/// A call's deadline its parked turn took away (`suspend`), until it
/// resumes (`resume`).
#[derive(Clone, Copy, Debug)]
pub(crate) struct Suspended {
    generation: u64,
    at: Instant,
}

impl Suspended {
    /// When it passes.
    // HOST(pure): reads the suspended deadline, no host access
    pub(crate) fn at(&self) -> Instant {
        self.at
    }
}

/// The current call's deadline, if one is armed, taken away with its
/// turn as it parks: no call is current meanwhile, so what the host runs
/// beside the parked turn neither takes it nor quits for it.
// HOST(logged-inverse): the agent call's deadline: taken away as its turn parks, put back
// by `resume' as it resumes (L1 §2.3)
pub(crate) fn suspend(signal: &QuitSignal) -> Option<Suspended> {
    let generation = CURRENT.load(Ordering::Acquire);
    if generation == 0 { return None; }
    let armed = alarm().armed.take();
    CHANGED.notify_one();
    // Taking the alarm under the current generation distinguishes a
    // pending expiry from one already delivered as Lisp's quit-flag.
    let pending = signal.take_deadline();
    CURRENT.store(0, Ordering::Release);
    let at = if pending { Instant::now() } else { armed?.at };
    Some(Suspended { generation, at })
}

/// SUSPENDED's call current again as its turn resumes: armed for what is
/// left of it, or passed now if it passed meanwhile.
// HOST(logged-inverse): the agent call's deadline: put back as its turn resumes, taken away
// again by `suspend' or `disarm' (L1 §2.3)
pub(crate) fn resume(signal: Arc<QuitSignal>, suspended: Suspended) {
    let Suspended { generation, at } = suspended;
    // It was armed once, so its thread runs.
    if at > Instant::now() { return set(Armed { generation, at, signal }); }
    CURRENT.store(generation, Ordering::Release);
    EXPIRED.store(generation, Ordering::Release);
    signal.set_deadline(true);
}

// HOST(pure): looks at the deadline flags
pub(crate) fn expired_is_current() -> bool {
    let current = CURRENT.load(Ordering::Acquire);
    current != 0 && EXPIRED.load(Ordering::Acquire) == current
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_refused_thread_is_an_error_and_the_next_call_starts_it() {
        if !crate::alone_tests::in_child() {
            return;
        }
        let signal = Arc::new(QuitSignal::new());
        let refused = arm_with(signal.clone(), 1, Duration::ZERO, || Err(io::Error::from_raw_os_error(libc::EAGAIN)));
        assert_eq!(refused.unwrap_err().raw_os_error(), Some(libc::EAGAIN));
        assert!(suspend(&signal).is_none(), "no call became current");
        arm(signal.clone(), 2, Duration::ZERO).unwrap();
        let end = Instant::now() + Duration::from_secs(10);
        while !signal.due() {
            assert!(Instant::now() < end, "the deadline never passed");
            std::thread::sleep(Duration::from_millis(1));
        }
        disarm(&signal);
    }
}
