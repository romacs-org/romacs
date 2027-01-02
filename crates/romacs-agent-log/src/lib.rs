//! Agent harnesses' own logs read as a chat's transcript: its end first,
//! the rest a page at a time as the chat asks, never the whole file.
//!
//! Romacs keeps no copy of a transcript.  A session's harness log is the
//! truth, read by one small adapter per harness, in the log's own order:
//! what the user saw stream.  This crate selects the lines a page shows and
//! the seams between them; what each line says stays the harness's Lisp
//! adapter's to read (`romacs-agent-claude-history--events`).
//!
//! A seam is neutral: `SeamKind::Earlier` says only that a line does not go
//! on from the conversation line before it (it continues from an earlier
//! point, or from one the log does not hold), never what the user did;
//! `SeamKind::Summarized` stands for a compaction's boundary.
//!
//! What is not read yet is a hole, named by a `u64` token: the chat shows a
//! line for it, and fills it from either side (`Transcript::fill`).  No fill
//! reads past its budget's cap (`Budget::cap`).  A record longer than
//! `Transcript::LARGE`, whatever the budget, is framed across fills and
//! shown, if at all, as one `Item::Large` row.  The caller places every
//! item by its offset: a seam a later fill decides may sit below rows an
//! earlier page gave.

#![forbid(unsafe_code)]

mod claude;
pub mod journal;
mod lines;
mod page;
pub mod romacs_index;
pub mod rows;
mod stat;
pub mod transcripts;
pub mod wire;

pub use page::{Budget, Direction, Error, Format, Item, Large, Line, Log, Page, Seam, SeamKind, Transcript};

/// A job's stop: true once its asker gave it up.
pub type Stop<'a> = &'a (dyn Fn() -> bool + Sync);

/// Run `f` across bounded data-parallel chunks when `items.len() >= threshold`.
pub(crate) fn par_map_chunks<T: Sync, R: Send>(
    items: &[T],
    threshold: usize,
    f: impl Fn(&[T]) -> R + Sync,
) -> Vec<R> {
    if items.len() < threshold {
        return vec![f(items)];
    }
    // HOST(available_parallelism, pure): query CPU parallelism for bounded read-only scans
    let threads = std::thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get).min(8);
    let chunk_size = items.len().div_ceil(threads).max(1);
    std::thread::scope(|scope| {
        let handles: Vec<_> = items
            .chunks(chunk_size)
            // HOST(pure): spawn pure data-parallel read-only worker over independent chunks
            .map(|chunk| scope.spawn(|| f(chunk)))
            .collect();
        // A chunk lost is no result: its panic is the caller's.
        handles.into_iter().map(|h| h.join().unwrap_or_else(|panic| std::panic::resume_unwind(panic))).collect()
    })
}

#[cfg(test)]
mod tests {
    #[test]
    #[should_panic(expected = "one chunk failed")]
    fn a_chunk_s_panic_is_not_a_shorter_answer() {
        let items: Vec<usize> = (0..64).collect();
        super::par_map_chunks(&items, 1, |chunk| assert!(!chunk.contains(&0), "one chunk failed"));
    }
}
