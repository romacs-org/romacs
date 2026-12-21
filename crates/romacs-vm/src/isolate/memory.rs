//! Memory of live workers: proportional set size on Linux, physical
//! footprint on macOS (`host::process_pss`). Reading `smaps_rollup` walks a
//! process's page tables, so the evaluator samples the pool off-thread
//! after the first dispatch. A pool with live workers none of which could be read
//! measures as None, apart from an empty pool's genuine zero; the Lisp
//! primitives still see 0 for both.
use super::{Isolates, Result, Worker};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError, Weak};

pub(super) struct PoolMemory {
    /// The processes to measure, as the evaluator last saw them.
    // CELL(Plain)
    pids: Mutex<Vec<i32>>,
    kilobytes: AtomicU64,
}

fn live_pid(worker: &Worker) -> Option<i32> {
    (worker.status.is_none() && worker.pid != 0).then_some(worker.pid)
}

/// The sum over PIDS as READ measures them, skipping a worker that exited
/// meanwhile. On Linux a page shared by workers counts once across the sum;
/// macOS's footprint is not proportional, so its sum can overstate. None when there were workers but
/// not one reading: accounting unavailable, not zero usage.
fn measure(pids: impl Iterator<Item = i32>, read: impl Fn(i32) -> Option<u64>) -> Option<u64> {
    let mut pids = pids.peekable();
    if pids.peek().is_none() {
        return Some(0);
    }
    pids.filter_map(read).reduce(u64::saturating_add)
}

/// The pool's kilobytes as the Lisp primitives see them: 0 when unavailable.
fn kilobytes(pids: impl Iterator<Item = i32>) -> u64 {
    measure(pids, crate::host::process_pss).unwrap_or(0)
}

impl PoolMemory {
    /// Measure every half second until the owning VM is gone.
    fn sample(memory: &Weak<Self>) {
        // HOST(thread): the pool's memory sampler thread, which holds no Vm
        crate::host::lower_priority(crate::host::Priority::Worker);
        loop {
            std::thread::sleep(std::time::Duration::from_millis(500));
            let Some(memory) = memory.upgrade() else { return };
            let pids = memory.pids.lock().unwrap_or_else(PoisonError::into_inner).clone();
            memory.kilobytes.store(kilobytes(pids.into_iter()), Ordering::Relaxed);
        }
    }
}

impl Isolates {
    /// Measure worker ID or the entire pool now, in kilobytes.
    pub(crate) fn pss(&self, id: Option<u64>) -> Result<u64> {
        let workers = &self.workers;
        if let Some(id) = id {
            let worker = workers.get(&id).ok_or_else(|| format!("no isolate {id}"))?;
            return Ok(live_pid(worker).and_then(crate::host::process_pss).unwrap_or(0));
        }
        Ok(kilobytes(workers.values().filter_map(live_pid)))
    }

    /// The latest sample in kilobytes. Only the first call measures here.
    pub(crate) fn pool_memory(&mut self) -> u64 {
        let pids: Vec<_> = self.workers.values().filter_map(live_pid).collect();
        if let Some(memory) = &self.pool_memory {
            *memory.pids.lock().unwrap_or_else(PoisonError::into_inner) = pids;
            return memory.kilobytes.load(Ordering::Relaxed);
        }
        let total = kilobytes(pids.iter().copied());
        let memory = Arc::new(PoolMemory { pids: Mutex::new(pids), kilobytes: total.into() });
        let sampler = Arc::downgrade(&memory);
        // Without the thread the figure stays as first measured.
        // HOST(pure): starts a thread of this process, no outside resource (rule 5)
        let _ = std::thread::Builder::new().name("romacs-pool-memory".into()).stack_size(64 * 1024).spawn(move || PoolMemory::sample(&sampler));
        self.pool_memory = Some(memory);
        total
    }
}

#[cfg(test)]
mod tests {
    use super::measure;

    fn read(pid: i32) -> Option<u64> {
        match pid {
            1 => Some(100),
            2 => Some(0),
            _ => None,
        }
    }

    #[test]
    fn an_empty_pool_is_a_genuine_zero() {
        assert_eq!(measure(std::iter::empty(), read), Some(0));
    }

    #[test]
    fn workers_read_as_zero_stay_zero() {
        assert_eq!(measure([2, 2].into_iter(), read), Some(0));
    }

    #[test]
    fn workers_none_of_which_read_are_unavailable() {
        assert_eq!(measure([3, 4].into_iter(), read), None);
    }

    #[test]
    fn an_unreadable_worker_is_skipped_from_the_sum() {
        assert_eq!(measure([1, 3, 2, 1].into_iter(), read), Some(200));
    }
}
