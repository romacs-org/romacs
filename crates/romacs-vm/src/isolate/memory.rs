//! Memory of live workers: proportional set size on Linux, physical
//! footprint on macOS (`host::process_pss`). Reading `smaps_rollup` walks a
//! process's page tables, so the evaluator samples the pool off-thread
//! after the first dispatch. A [`Reading`] keeps a worker that could not be
//! read apart from one that holds nothing.
use super::{Isolates, Result, Worker};
use std::sync::{Arc, Mutex, PoisonError, Weak};

/// What a measure of some workers found: KILOBYTES summed over those read,
/// None when some were live and not one could be read; UNREAD, how many
/// were live and could not be (exited meanwhile, or the system refused).
/// No live worker is a genuine zero: `Some(0)` with none unread.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Reading {
    pub(crate) kilobytes: Option<u64>,
    pub(crate) unread: u64,
}

impl Reading {
    /// PIDS as READ measures them. On Linux a page shared by workers counts
    /// once across the sum; macOS's footprint is not proportional, so its
    /// sum can overstate.
    fn of(pids: impl Iterator<Item = i32>, read: impl Fn(i32) -> Option<u64>) -> Self {
        let (mut total, mut read_any, mut unread) = (0_u64, false, 0);
        for pid in pids {
            match read(pid) {
                Some(kilobytes) => (total, read_any) = (total.saturating_add(kilobytes), true),
                None => unread += 1,
            }
        }
        Self { kilobytes: (read_any || unread == 0).then_some(total), unread }
    }

    fn measure(pids: impl Iterator<Item = i32>) -> Self {
        Self::of(pids, crate::host::process_pss)
    }
}

pub(super) struct PoolMemory {
    // CELL(Plain)
    state: Mutex<Sample>,
}

/// The processes to measure, as the evaluator last saw them, and their
/// latest reading.
struct Sample {
    pids: Vec<i32>,
    reading: Reading,
}

fn live_pid(worker: &Worker) -> Option<i32> {
    (worker.status.is_none() && worker.pid != 0).then_some(worker.pid)
}

impl PoolMemory {
    fn state(&self) -> std::sync::MutexGuard<'_, Sample> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The sampler's thread, measuring MEMORY.
    fn start(memory: Weak<Self>) -> std::io::Result<()> {
        // HOST(pure): starts a thread of this process, no outside resource (rule 5)
        std::thread::Builder::new().name("romacs-pool-memory".into()).stack_size(64 * 1024).spawn(move || Self::sample(&memory)).map(drop)
    }

    /// Measure every half second until the owning VM is gone.
    fn sample(memory: &Weak<Self>) {
        // HOST(thread): the pool's memory sampler thread, which holds no Vm
        crate::host::lower_thread_priority(crate::host::Priority::Worker);
        loop {
            std::thread::sleep(std::time::Duration::from_millis(500));
            let Some(memory) = memory.upgrade() else { return };
            let pids = memory.state().pids.clone();
            let reading = Reading::measure(pids.into_iter());
            memory.state().reading = reading;
        }
    }
}

impl Isolates {
    /// Measure worker ID, or the entire pool, now. A worker that has ended
    /// holds nothing.
    pub(crate) fn pss(&self, id: Option<u64>) -> Result<Reading> {
        let workers = &self.workers;
        if let Some(id) = id {
            let worker = workers.get(&id).ok_or_else(|| format!("no isolate {id}"))?;
            return Ok(Reading::measure(live_pid(worker).into_iter()));
        }
        Ok(Reading::measure(workers.values().filter_map(live_pid)))
    }

    /// The pool's latest sample. Only the call that starts the sampler
    /// measures here.
    pub(crate) fn pool_memory(&mut self) -> Reading {
        self.pool_memory_from(PoolMemory::start)
    }

    /// `pool_memory`, its sampler started by START. While none can be had the
    /// live workers read as unread: a figure kept would go stale, and one
    /// taken at every call would hold the evaluator.
    fn pool_memory_from(&mut self, start: impl FnOnce(Weak<PoolMemory>) -> std::io::Result<()>) -> Reading {
        let pids: Vec<_> = self.workers.values().filter_map(live_pid).collect();
        if let Some(memory) = &self.pool_memory {
            let mut state = memory.state();
            state.pids = pids;
            return state.reading;
        }
        let unread = Reading::of(pids.iter().copied(), |_| None);
        let memory = Arc::new(PoolMemory { state: Mutex::new(Sample { pids, reading: unread }) });
        if start(Arc::downgrade(&memory)).is_err() { return unread; }
        let reading = Reading::measure(memory.state().pids.iter().copied());
        memory.state().reading = reading;
        self.pool_memory = Some(memory);
        reading
    }
}

#[cfg(test)]
mod tests {
    use super::{Isolates, Reading};

    fn read(pid: i32) -> Option<u64> {
        match pid {
            1 => Some(100),
            2 => Some(0),
            _ => None,
        }
    }

    fn reading(pids: &[i32]) -> Reading {
        Reading::of(pids.iter().copied(), read)
    }

    #[test]
    fn an_empty_pool_is_a_genuine_zero() {
        assert_eq!(reading(&[]), Reading { kilobytes: Some(0), unread: 0 });
    }

    #[test]
    fn workers_read_as_zero_stay_zero() {
        assert_eq!(reading(&[2, 2]), Reading { kilobytes: Some(0), unread: 0 });
    }

    #[test]
    fn workers_none_of_which_read_are_unavailable() {
        assert_eq!(reading(&[3, 4]), Reading { kilobytes: None, unread: 2 });
    }

    /// The figure neither stays as first measured nor is measured here
    /// while no sampler starts; the first that starts serves from then on.
    #[test]
    fn without_a_sampler_live_workers_read_as_unread() {
        let mut pool = Isolates::default();
        let refused = |_| Err(std::io::ErrorKind::WouldBlock.into());
        let work = |pool: &mut Isolates| {
            let (ours, _) = crate::host::socketpair().unwrap();
            pool.add_worker(ours, crate::host::pid().cast_signed(), None, None);
        };
        assert_eq!(pool.pool_memory_from(refused), Reading { kilobytes: Some(0), unread: 0 });
        work(&mut pool);
        assert_eq!(pool.pool_memory_from(refused), Reading { kilobytes: None, unread: 1 });
        work(&mut pool);
        assert_eq!(pool.pool_memory_from(refused), Reading { kilobytes: None, unread: 2 });
        let read = pool.pool_memory_from(|_| Ok(()));
        assert!(read.kilobytes > Some(0) && read.unread == 0, "{read:?}");
        assert_eq!(pool.pool_memory_from(|_| panic!("a second sampler")), read);
    }

    #[test]
    fn a_partial_reading_sums_what_it_read_and_counts_the_rest() {
        assert_eq!(reading(&[1, 3, 2, 1]), Reading { kilobytes: Some(200), unread: 1 });
        assert_eq!(reading(&[2, 3]), Reading { kilobytes: Some(0), unread: 1 });
    }
}
