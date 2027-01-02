//! Zero-copy chunk access on the pieces and [`Text`] for streaming file I/O.

use crate::chunk::{Chunk, Encoding};
use crate::text::{BytePiece, Piece, PieceBody, PieceData, Text, TextPiece};
use std::ops::{ControlFlow, Range};

fn slice_has_extended_raw(bytes: &[u8], enc: Encoding) -> bool {
    match enc {
        Encoding::Internal { utf8: true } => false,
        Encoding::Raw { .. } => bytes.iter().any(|&b| (0xF4..=0xFB).contains(&b)),
        Encoding::Internal { utf8: false } => bytes
            .windows(2)
            .any(|w| w[0] == 0xC1 && (0xB4..=0xBB).contains(&w[1])),
    }
}

impl PieceBody {
    /// Backing storage bytes owned by this piece, for heap accounting.
    #[must_use]
    pub fn storage_bytes(&self, capacity: bool) -> usize {
        match self.data() {
            PieceData::Inline { .. } => 0,
            PieceData::Chunks(chunks) => chunks
                .iter()
                .map(|c| if capacity { c.buf.capacity() } else { c.end - c.start })
                .sum(),
        }
    }
}

impl TextPiece {
    /// Whether the piece contains raw octets in `0xF4..=0xFB`
    /// that could form Emacs-extended UTF-8 (`> U+10FFFF`) or five-byte forms.
    #[must_use]
    pub fn has_extended_utf8_raw(&self) -> bool {
        if !self.has_raw() {
            return false;
        }
        match self.data() {
            PieceData::Inline { buf, len, enc } => {
                slice_has_extended_raw(&buf[..usize::from(*len)], *enc)
            }
            PieceData::Chunks(chunks) => chunks
                .iter()
                .any(|c| slice_has_extended_raw(c.raw_slice(), c.enc)),
        }
    }
}

impl BytePiece {
    /// Visit raw backing slices of this piece in order without copying.
    pub fn for_each_raw_slice<B>(
        &self,
        mut f: impl FnMut(&[u8]) -> ControlFlow<B>,
    ) -> ControlFlow<B> {
        match self.data() {
            PieceData::Inline { buf, len, .. } => {
                let s = &buf[..usize::from(*len)];
                if !s.is_empty() {
                    f(s)?;
                }
            }
            PieceData::Chunks(chunks) => {
                for c in chunks.iter() {
                    let s = c.raw_slice();
                    if !s.is_empty() {
                        f(s)?;
                    }
                }
            }
        }
        ControlFlow::Continue(())
    }

    /// Copy raw byte range `range` of the piece into `out`.
    pub fn copy_raw_range(&self, range: Range<usize>, out: &mut Vec<u8>) {
        if range.is_empty() {
            return;
        }
        let mut off = 0usize;
        let _ = self.for_each_raw_slice(|slice| {
            let end = off + slice.len();
            if end > range.start && off < range.end {
                let lo = range.start.saturating_sub(off);
                let hi = range.end.min(end) - off;
                out.extend_from_slice(&slice[lo..hi]);
            }
            off = end;
            if off >= range.end {
                ControlFlow::Break(())
            } else {
                ControlFlow::Continue(())
            }
        });
    }

    /// Flatten the piece's raw bytes into a contiguous `Vec<u8>`.
    #[must_use]
    pub fn to_raw_vec(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.len());
        let _ = self.for_each_raw_slice::<()>(|slice| {
            out.extend_from_slice(slice);
            ControlFlow::Continue(())
        });
        out
    }
}

impl Text {
    /// Extract the entire text as a [`Piece`] sharing every backing chunk (zero copy).
    #[must_use]
    pub fn to_piece(&self) -> Piece {
        let chunks: Vec<Chunk> = self.tree().items().cloned().collect();
        Piece::from_chunks(chunks, self.is_multibyte())
    }
}
