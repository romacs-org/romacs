//! The bytes of an insertion payload, inline or in shared chunks. Which kind
//! of text they are is `typed.rs`'s.
use crate::chunk::{Chunk, Encoding, TextSummary, append_expanded, count_internal_metrics, count_raw_metrics};
use crate::tree::{CumulativeSummary, Item, Tree};
use std::any::Any;
use std::borrow::Cow;
use std::fmt;
use std::sync::{Arc, Weak};

/// Maximum raw byte length stored inline in a [`PieceBody`] without heap allocation.
pub(super) const INLINE_MAX: usize = 32;

#[derive(Clone)]
pub(crate) enum PieceData {
    Inline {
        buf: [u8; INLINE_MAX],
        len: u8,
        enc: Encoding,
    },
    Chunks(Arc<[Chunk]>),
}

/// BYTES in an inline buffer, None when they are too many.
fn inline_bytes(bytes: &[u8]) -> Option<([u8; INLINE_MAX], u8)> {
    let mut buf = [0; INLINE_MAX];
    buf.get_mut(..bytes.len())?.copy_from_slice(bytes);
    Some((buf, u8::try_from(bytes.len()).ok()?))
}

/// An immutable payload, of either kind: small ones (`<= 32` bytes) live
/// inline with zero heap allocations; larger ones are a list of bounded shared
/// chunks. Cloning is O(1); insertion into a text shares the chunk backings.
/// Reached only through the typed pieces, which deref to it.
#[derive(Clone)]
pub struct PieceBody {
    data: PieceData,
    summary: TextSummary,
}

impl Default for PieceBody {
    fn default() -> Self {
        Self {
            data: PieceData::Inline {
                buf: [0; INLINE_MAX],
                len: 0,
                enc: Encoding::Internal { utf8: true },
            },
            summary: TextSummary::default(),
        }
    }
}

impl fmt::Debug for PieceBody {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PieceBody")
            .field("len", &self.len())
            .field("chars", &self.len_chars())
            .finish_non_exhaustive()
    }
}

impl PartialEq for PieceBody {
    fn eq(&self, other: &Self) -> bool {
        self.len() == other.len()
            && self.len_chars() == other.len_chars()
            && self.to_internal().as_ref() == other.to_internal().as_ref()
    }
}

impl Eq for PieceBody {}

impl PieceBody {
    /// Valid UTF-8 held inline, None when it is too long.
    pub(super) fn inline_utf8(bytes: &[u8]) -> Option<Self> {
        let (buf, len) = inline_bytes(bytes)?;
        let (chars, newlines) = count_internal_metrics(bytes);
        let enc = Encoding::Internal { utf8: true };
        Some(Self {
            data: PieceData::Inline { buf, len, enc },
            summary: enc.summary(bytes.len(), chars, newlines, 0, crate::chunk::non_printable(bytes)),
        })
    }

    /// Octets held inline, None when they are too many.
    pub(super) fn inline_raw(bytes: &[u8], multibyte: bool) -> Option<Self> {
        let (buf, len) = inline_bytes(bytes)?;
        Some(Self::inline_octets(buf, len, multibyte))
    }

    pub(super) fn inline_octets(buf: [u8; INLINE_MAX], len: u8, multibyte: bool) -> Self {
        let bytes = &buf[..usize::from(len)];
        let (high, newlines) = count_raw_metrics(bytes);
        let enc = Encoding::raw(multibyte, high);
        Self {
            summary: enc.summary(bytes.len(), bytes.len(), newlines, high, crate::chunk::non_printable(bytes)),
            data: PieceData::Inline { buf, len, enc },
        }
    }

    pub(super) fn from_chunks(chunks: Vec<Chunk>) -> Self {
        if chunks.is_empty() {
            return Self::default();
        }
        let summary = chunks
            .iter()
            .fold(TextSummary::default(), |acc, c| acc.add(&c.summary()));
        Self {
            data: PieceData::Chunks(Arc::from(chunks)),
            summary,
        }
    }

    /// Push the payload's chunks onto OUT, sharing their backings.
    pub(super) fn append_chunks(&self, out: &mut Vec<Chunk>) {
        if self.is_empty() {
            return;
        }
        match &self.data {
            PieceData::Inline { buf, len, enc } => {
                out.push(Chunk::fresh(&buf[..usize::from(*len)], *enc, &self.summary, 0));
            }
            PieceData::Chunks(chunks) => out.extend(chunks.iter().cloned()),
        }
    }

    pub(crate) fn data(&self) -> &PieceData {
        &self.data
    }

    pub(super) fn summary(&self) -> &TextSummary {
        &self.summary
    }

    /// Whether the piece contains any `\n` byte, in O(1).
    #[must_use]
    pub fn has_newlines(&self) -> bool {
        self.summary.newlines > 0
    }

    /// Whether every byte in the piece is 7-bit ASCII, in O(1).
    #[must_use]
    pub fn is_ascii(&self) -> bool {
        !self.summary.non_ascii()
    }

    /// GNU byte length of the piece.
    #[must_use]
    pub fn len(&self) -> usize {
        self.summary.bytes
    }

    /// Character count of the piece.
    #[must_use]
    pub fn len_chars(&self) -> usize {
        self.summary.chars
    }

    /// Whether the piece holds nothing.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.summary.bytes == 0
    }

    /// Whether the piece carries any raw (non-UTF-8) bytes.
    #[must_use]
    pub fn has_raw(&self) -> bool {
        self.summary.has_raw()
    }

    /// Weak handles to each chunk's backing allocation, for retention tests.
    #[must_use]
    pub fn weak_backings(&self) -> Vec<Weak<dyn Any + Send + Sync>> {
        match &self.data {
            PieceData::Inline { .. } => Vec::new(),
            PieceData::Chunks(chunks) => chunks
                .iter()
                .map(|c| Arc::downgrade(&c.buf) as Weak<dyn Any + Send + Sync>)
                .collect(),
        }
    }

    /// GNU's internal byte form of the piece.
    #[must_use]
    pub fn to_internal(&self) -> Cow<'_, [u8]> {
        if self.is_empty() {
            return Cow::Borrowed(&[]);
        }
        match &self.data {
            PieceData::Inline { buf, len, enc } => {
                let raw = &buf[..usize::from(*len)];
                if *enc != (Encoding::Raw { multibyte: true }) {
                    return Cow::Borrowed(raw);
                }
                let mut out = Vec::with_capacity(self.len());
                append_expanded(raw, self.len(), &mut out);
                Cow::Owned(out)
            }
            PieceData::Chunks(chunks) => {
                if let [only] = chunks.as_ref()
                    && let Some(bytes) = only.internal_bytes()
                {
                    return Cow::Borrowed(bytes);
                }
                let mut out = Vec::with_capacity(self.len());
                for c in chunks.iter() {
                    c.append_internal(0..c.gnu_len(), &mut out);
                }
                Cow::Owned(out)
            }
        }
    }

    /// Build a tree sharing this piece's bounded chunk backings.
    pub(super) fn to_tree(&self) -> Tree<Chunk> {
        if self.is_empty() {
            return Tree::default();
        }
        match &self.data {
            PieceData::Inline { buf, len, enc } => {
                // Leave room for successive keystrokes in a new inline insertion.
                let chunk = Chunk::fresh(&buf[..usize::from(*len)], *enc, &self.summary, 256);
                Tree::from_items([chunk])
            }
            PieceData::Chunks(chunks) => Tree::from_items(chunks.iter().cloned()),
        }
    }
}
