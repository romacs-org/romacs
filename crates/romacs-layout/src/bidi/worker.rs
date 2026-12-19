//! Neither unicode-bidi nor `HarfRust` offers a stop callback.
//! One worker takes owned requests. A cancelled caller drops its private
//! reply channel, so a late answer cannot reach any subsequent layout.
use romacs_layout_input::cancel::check;
use std::sync::{OnceLock, mpsc::{self, RecvTimeoutError, SyncSender, TrySendError}};
use std::time::Duration;

type Job = Box<dyn FnOnce() + Send>;
const INTERVAL: Duration = Duration::from_millis(2);
pub(crate) const LARGE: usize = 64 * 1024;

fn worker() -> Result<&'static SyncSender<Job>, String> {
    static WORKER: OnceLock<Result<SyncSender<Job>, String>> = OnceLock::new();
    WORKER.get_or_init(|| {
        let (send, receive) = mpsc::sync_channel::<Job>(0);
        std::thread::Builder::new().name("romacs-bidi".into()).spawn(move || {
            for job in receive { job(); }
        }).map_err(|e| e.to_string())?;
        Ok(send)
    }).as_ref().map_err(Clone::clone)
}

pub(crate) fn run<T: Send + 'static>(compute: impl FnOnce() -> T + Send + 'static) -> Result<T, String> {
    check()?;
    let worker = worker()?;
    let (send, receive) = mpsc::channel();
    let mut job: Job = Box::new(move || { let _ = send.send(compute()); });
    // Rendezvous instead of queueing many obsolete paragraphs behind
    // the one library call that may still be running.
    loop {
        check()?;
        match worker.try_send(job) {
            Ok(()) => break,
            Err(TrySendError::Disconnected(_)) => return Err("bidi worker stopped".into()),
            Err(TrySendError::Full(pending)) => {
                job = pending;
                std::thread::sleep(INTERVAL);
            }
        }
    }
    loop {
        check()?;
        match receive.recv_timeout(INTERVAL) {
            Ok(answer) => { check()?; return Ok(answer); }
            Err(RecvTimeoutError::Disconnected) => return Err("bidi worker stopped".into()),
            Err(RecvTimeoutError::Timeout) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use romacs_layout_input::cancel::{STOPPED, with_probe};

    #[test]
    fn cancelled_receiver_never_waits_for_or_reuses_a_late_answer() {
        let (entered, started) = mpsc::channel();
        let (finish, release) = mpsc::channel();
        let answer = with_probe(move || started.try_recv().is_ok(), || run(move || {
            entered.send(()).unwrap();
            release.recv_timeout(Duration::from_secs(5)).unwrap();
            1
        }));
        finish.send(()).unwrap();
        assert_eq!(answer.unwrap_err(), STOPPED);
        assert_eq!(run(|| 2).unwrap(), 2);
    }
}
