//! A fit of FSRS weights on a worker (`prims/fsrs.rs`): the crate's
//! optimizer may take seconds over a long history, so the turn that asked
//! parks, others run meanwhile, and giving the wait up stops the fit.
use super::{Fault, Leaf};
use super::job_wait::Parked;
use crate::prim::{Next, Step};
use crate::prim::prims::fsrs::{Fitted, Review, fit};
use crate::worker_jobs::{JobTickets, Pool};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};

impl Parked for Fitted {
    const SITE: &'static str = "fsrs";
    const WAITING: &'static str = "Fitting FSRS weights";
    fn waits(vm: &mut crate::Vm) -> &mut JobTickets<Self> {
        &mut vm.fsrs_jobs
    }
    fn finish(self, cx: &mut Leaf<'_>, _: &[super::Value]) -> Next {
        self.value(cx).map(Step::Done)
    }
}

impl Leaf<'_> {
    /// REVIEWS fitted while the turn parks. An isolate worker, which must
    /// hold no thread and is off the main VM already, fits in place.
    pub(crate) fn fsrs_fit(&mut self, reviews: Vec<Review>) -> Next {
        static POOL: OnceLock<Option<Pool>> = OnceLock::new();
        let progress = Arc::new(Mutex::default());
        if self.vm.isolate_has_parent() {
            return fit(reviews, progress, &|| false).finish(self, &[]);
        }
        let failed = |why: &dyn std::fmt::Display| Fault::Error(format!("{}: {why}", Fitted::WAITING));
        let pool = POOL.get_or_init(|| Pool::new("fsrs", 1)).as_ref().ok_or_else(|| failed(&"worker unavailable"))?;
        let shared = Arc::clone(&progress);
        let ticket = pool.start(move |stop| fit(reviews, shared, stop), Fitted::panicked).map_err(|error| failed(&error))?;
        self.job_park(ticket.aborting(move || progress.lock().unwrap_or_else(PoisonError::into_inner).want_abort = true), &[])
    }
}
