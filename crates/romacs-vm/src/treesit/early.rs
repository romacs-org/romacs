//! A buffer's first parse, on a thread of its own before a parser asks for
//! its tree, and the slots such threads take.
use super::{Change, Core, Finished, Reader, ahead, bound, native};
use crate::text::{FrozenText, TextBody};
use std::cell::RefCell;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc;

/// The most first parses running at once, whatever a session visits.
pub(super) const EARLY_LIMIT: usize = 4;
static EARLY_RUNNING: AtomicUsize = AtomicUsize::new(0);
/// Whether a first parse ended since `take_early_landed`.
static EARLY_LANDED: AtomicBool = AtomicBool::new(false);
/// Whether a first parse ended since the last call.
pub(crate) fn take_early_landed() -> bool {
    EARLY_LANDED.swap(false, Ordering::Relaxed)
}
/// A first parse is over: a window left plain for it can have its faces.
pub(crate) fn note_early_landed() {
    EARLY_LANDED.store(true, Ordering::Relaxed);
}
/// One running first parse, counted until its thread ends.
pub(crate) struct EarlySlot;
impl EarlySlot {
    /// A slot, unless too many are running.
    pub(crate) fn take() -> Option<Self> {
        EARLY_RUNNING.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| (n < EARLY_LIMIT).then_some(n + 1)).ok().map(|_| EarlySlot)
    }
}
/// Whether no thread holds a frozen text, which shares its rope's reference
/// counts with the live one.
pub(crate) fn early_idle() -> bool {
    EARLY_RUNNING.load(Ordering::Relaxed) == 0
}
impl Drop for EarlySlot {
    fn drop(&mut self) {
        EARLY_RUNNING.fetch_sub(1, Ordering::Relaxed);
    }
}

/// The most edits a tree from an early parse catches up with: more, and a
/// parse from nothing is as good.
const EARLY_CHANGES_LIMIT: usize = 1024;

/// A first parse on a thread of its own, overlapping what a visit does
/// before a parser asks for the tree (`set-auto-mode`, the mode's body),
/// and whatever a person types while it runs: it reads a frozen copy of the
/// text, and the changes made since are kept to edit its tree with. Dropped,
/// the thread stops.
pub(crate) struct Early {
    pub language: native::Language,
    pub visible: (i64, i64),
    /// The text's changes since the copy; None past `EARLY_CHANGES_LIMIT`.
    /// The thread parses for as long as what stands with them is held.
    // CELL(Plain)
    changes: RefCell<Option<(std::sync::Arc<()>, Vec<Change>)>>,
    result: ahead::Receipt<Result<native::Loose, bound::Refused>>,
}
impl Early {
    /// The parse of TEXT's VISIBLE region (1-based bytes) in SLOT, calling
    /// WAKE when it ends.
    pub(crate) fn start(slot: EarlySlot, language: native::Language, text: FrozenText, visible: (i64, i64),
                        wake: Option<std::sync::Arc<dyn Fn() + Send + Sync>>) -> Option<Self> {
        let (sender, receiver) = mpsc::channel();
        let (grammar, wanted) = (language.clone(), std::sync::Arc::new(()));
        let asked = std::sync::Arc::downgrade(&wanted);
        // HOST(pure): starts a thread of this process, no outside resource (rule 5)
        std::thread::Builder::new().name("treesit-parse".into()).spawn(move || {
            let text = text;
            let mut parser = native::Parser::new();
            parser.set_language(&grammar);
            let tree = parser.parse(None, &Reader::new(Some(&text), visible), &asked);
            // The slot outlives the text, and is free before the wake, so
            // the frame it wakes finds it for a parse waiting on one.
            drop(text);
            drop(slot);
            let _ = sender.send(ahead::parsed(tree, native::Tree::loose));
            note_early_landed();
            if let Some(wake) = wake { wake(); }
        }).ok()?;
        Some(Self { language, visible, changes: RefCell::new(Some((wanted, Vec::new()))), result: ahead::Receipt::Waiting { receiver } })
    }
    /// Whether the thread has sent its result.
    pub(crate) fn ready(&mut self) -> bool {
        // HOST(pure): waits on a thread of this process, no outside peer (rule 5)
        self.wait(std::time::Duration::ZERO)
    }
    /// Whether the thread has sent its result (or ended without one),
    /// waiting at most SLICE for it.
    pub(crate) fn wait(&mut self, slice: std::time::Duration) -> bool {
        // HOST(pure): receives only from the in-process parser thread (rule 5)
        self.result.wait(slice)
    }
    /// Whether a parser of LANGUAGE that sees LENGTH bytes whole can use
    /// this parse's tree (`ts_early_tree`), and the thread is still on it.
    pub(crate) fn pending_for(&mut self, language: Option<&native::Language>, sees_all: bool) -> bool {
        sees_all && language == Some(&self.language) && self.pending()
    }
    /// Whether a parser asking now would wait for a tree it can use.
    pub(crate) fn pending(&mut self) -> bool {
        self.changes.borrow().is_some() && !self.ready()
    }
    /// The refusal of the text, unchanged since the copy, when that is what
    /// the thread sent.
    pub(crate) fn refused(&self) -> Option<bound::Refused> {
        let unchanged = self.changes.borrow().as_ref().is_some_and(|(_, list)| list.is_empty());
        match self.result {
            ahead::Receipt::Ready(Some(Err(refused))) if unchanged => Some(refused),
            _ => None,
        }
    }
    pub(super) fn record(&self, change: Change) {
        let mut changes = self.changes.borrow_mut();
        if let Some((_, list)) = changes.as_mut() {
            list.push(change);
            if list.len() > EARLY_CHANGES_LIMIT {
                *changes = None;
            }
        }
    }
    /// The tree, waiting for the thread, as `Core::record` left it after the
    /// text's changes since the copy, with the region those left and whether
    /// there were any.
    pub(crate) fn finish(self, text: &TextBody) -> Option<Finished> {
        let (_wanted, changes) = self.changes.into_inner()?;
        let tree = match self.result {
            ahead::Receipt::Ready(tree) => tree,
            ahead::Receipt::Waiting { receiver } => receiver.recv().ok()?,
        }?.ok()?;
        Core::replay(self.visible, tree.tree(), &changes, text)
    }
}

#[cfg(test)]
mod tests {
    use super::{EARLY_LIMIT, EarlySlot, early_idle};

    #[test]
    fn early_slots_stop_at_the_limit_and_all_come_back() {
        let slots: Vec<_> = std::iter::from_fn(EarlySlot::take).collect();
        assert_eq!(slots.len(), EARLY_LIMIT);
        assert!(EarlySlot::take().is_none() && EarlySlot::take().is_none());
        drop(slots);
        assert!(early_idle());
        assert!(EarlySlot::take().is_some());
        assert!(early_idle());
    }
}
