//! The buffer store: every buffer's text, text properties, markers,
//! overlays and narrowing, as Rust data. Undo and buffer-local variables
//! stay with the VM.
//!
//! A [`Buffer`] value is a snapshot: cloning it is O(1), and edits to one
//! clone never show in another. Lisp values
//! are opaque handles ([`Value`]), held and compared, never interpreted:
//! the VM roots a handle while a copy of it lives, by counting clones and
//! drops, so the store keeps no registry of what it holds.
//!
//! A text holds at most [`buffer::MAX_LEN`] bytes (4 GiB less 2): marker
//! and overlay positions are `u32`. An edit past it is refused before it
//! changes anything, with `Error::TooLong`.

#![forbid(unsafe_code)]

pub mod anchors;
pub mod apply;
pub mod buffer;
mod chunk;
mod cursor;
mod cuts;
pub mod internal;
mod itree;
#[cfg(test)]
mod live;
pub mod ops;
pub mod overlays;
mod persist;
mod piece_io;
mod positions;
pub mod props;
pub mod recode;
pub mod runs;
mod spans;
pub mod text;
mod tree;

pub use anchors::{AnchorId, Bias};
pub use apply::{Delta, PropChange, Removed};
pub use buffer::{Buffer, Error, Place};
pub use chunk::{CHUNK_BYTES, Slice};
pub use cursor::ReadCursor;
pub use ops::{Insert, Op, OverlayEdit, PropEdit};
pub use props::{Key, PropSet, Typed, Value};
pub use recode::Recode;
pub use runs::{Dir, Runs};
pub use spans::Deleted;
pub use text::{ChunksFrom, Cursor, Piece, Text, Work};
