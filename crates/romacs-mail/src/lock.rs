//! What a panic under a lock means to the next to take it, for all of the crate.

use crate::db::fast_index::FastIndex;
use crate::model::MailError;
use std::sync::{Mutex, MutexGuard, PoisonError, RwLock, RwLockReadGuard, RwLockWriteGuard};

/// Take a value that every step under its lock leaves whole: it is as good as before.
pub(crate) fn hold<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    value.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The index in memory changes in many steps, and one cut short is no index:
/// nothing answers from it any more.
fn broken<T>(_: PoisonError<T>) -> MailError {
    MailError::Internal("index lock poisoned".into())
}

pub(crate) fn read(index: &RwLock<FastIndex>) -> Result<RwLockReadGuard<'_, FastIndex>, MailError> {
    index.read().map_err(broken)
}

pub(crate) fn write(index: &RwLock<FastIndex>) -> Result<RwLockWriteGuard<'_, FastIndex>, MailError> {
    index.write().map_err(broken)
}
