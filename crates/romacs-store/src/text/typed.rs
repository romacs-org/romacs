//! The two kinds of payload a store takes, and the either-kind payload an
//! op carries. A kind is fixed where a payload is made, so bytes become
//! text only by a conversion that names how they are read.
use super::Text;
use super::piece::{INLINE_MAX, PieceBody, PieceData};
use crate::buffer::Error;
use crate::chunk::{
    Chunk, ScanMode, chunks_from_raw_iter, chunks_from_string, scan_owned_chunks, scan_sources,
};
use crate::internal::Unheld;
use std::ops::Deref;
use std::sync::Arc;

/// Characters, for a multibyte text.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TextPiece(PieceBody);

/// Octets, each one character, for a unibyte text.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BytePiece(PieceBody);

/// What an op inserts or a deletion removes. A buffer's mode is a run-time
/// value, so ops carry the kind and [`Buffer::apply`](crate::Buffer::apply)
/// checks it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Piece {
    Text(TextPiece),
    Bytes(BytePiece),
}

impl Deref for TextPiece {
    type Target = PieceBody;
    fn deref(&self) -> &PieceBody {
        &self.0
    }
}

impl Deref for BytePiece {
    type Target = PieceBody;
    fn deref(&self) -> &PieceBody {
        &self.0
    }
}

impl Deref for Piece {
    type Target = PieceBody;
    fn deref(&self) -> &PieceBody {
        match self {
            Self::Text(piece) => &piece.0,
            Self::Bytes(piece) => &piece.0,
        }
    }
}

impl From<TextPiece> for Piece {
    fn from(piece: TextPiece) -> Self {
        Self::Text(piece)
    }
}

impl From<BytePiece> for Piece {
    fn from(piece: BytePiece) -> Self {
        Self::Bytes(piece)
    }
}

impl TextPiece {
    /// Plain Unicode text.
    #[must_use]
    pub fn plain(text: &str) -> Self {
        PieceBody::inline_utf8(text.as_bytes())
            .map_or_else(|| Self::from_string(text.to_owned()), Self)
    }

    /// Owned UTF-8 text (zero copy when `<= 32 KiB`, bounded chunks otherwise).
    #[must_use]
    pub fn from_string(text: String) -> Self {
        Self(PieceBody::from_chunks(chunks_from_string(text)))
    }

    /// Sequence of chunk-sized GNU internal byte buffers (zero copy for each
    /// `<= 32 KiB` buffer, with a bounded cross-chunk carry).
    ///
    /// # Errors
    /// `Unheld` for a five-byte character or bytes that are not internal form.
    pub fn from_internal_chunks(chunks: impl IntoIterator<Item = Vec<u8>>) -> Result<Self, Unheld> {
        Ok(Self(PieceBody::from_chunks(scan_owned_chunks(
            chunks,
            ScanMode::Internal,
        )?)))
    }

    /// Owned GNU internal multibyte bytes.
    ///
    /// # Errors
    /// `Unheld` for a five-byte character or bytes that are not internal form.
    pub fn from_internal(bytes: Vec<u8>) -> Result<Self, Unheld> {
        Self::from_internal_chunks([bytes])
    }

    /// GNU internal multibyte bytes.
    ///
    /// # Errors
    /// `Unheld` for text a buffer cannot hold.
    pub fn internal(bytes: &[u8]) -> Result<Self, Unheld> {
        if bytes.len() <= INLINE_MAX
            && simdutf8::basic::from_utf8(bytes).is_ok()
            && let Some(body) = PieceBody::inline_utf8(bytes)
        {
            return Ok(Self(body));
        }
        Self::from_internal(bytes.to_vec())
    }
}

impl BytePiece {
    /// Octets: every byte has GNU width 1.
    #[must_use]
    pub fn octets(octets: &[u8]) -> Self {
        PieceBody::inline_raw(octets, false).map_or_else(|| Self::from_raw(octets.to_vec()), Self)
    }

    /// Owned raw bytes (copied once into bounded `<= 32 KiB` chunk buffers when larger).
    #[must_use]
    pub fn from_raw(bytes: Vec<u8>) -> Self {
        Self::from_raw_chunks([bytes])
    }

    /// Sequence of chunk-sized raw byte buffers (zero copy for each `<= 32 KiB` buffer).
    #[must_use]
    pub fn from_raw_chunks(chunks: impl IntoIterator<Item = Vec<u8>>) -> Self {
        Self(PieceBody::from_chunks(chunks_from_raw_iter(chunks)))
    }

    /// Each octet above 127 as its raw-byte character (`#x3FFF00 + b`),
    /// sharing every chunk's bytes.
    #[must_use]
    pub fn into_raw_text(self) -> TextPiece {
        if self.is_ascii() {
            return TextPiece(self.0);
        }
        TextPiece(match self.0.data() {
            PieceData::Inline { buf, len, .. } => PieceBody::inline_octets(*buf, *len, true),
            PieceData::Chunks(chunks) => {
                PieceBody::from_chunks(chunks.iter().map(Chunk::to_raw_multibyte).collect())
            }
        })
    }

    /// The octets read as UTF-8, those that are not as raw-byte characters,
    /// without copying valid chunks.
    #[must_use]
    pub fn decode_utf8_mixed(self) -> TextPiece {
        if self.is_ascii() {
            return TextPiece(self.0);
        }
        let decoded = match self.0.data() {
            PieceData::Inline { .. } => scan_owned_chunks([self.to_raw_vec()], ScanMode::Mixed),
            PieceData::Chunks(chunks) => {
                let sources = chunks.iter().map(|c| (Arc::clone(&c.buf), c.start, c.end));
                scan_sources(sources, ScanMode::Mixed, None)
            }
        };
        TextPiece(PieceBody::from_chunks(decoded.unwrap_or_default()))
    }
}

impl Piece {
    /// Owned raw bytes for a buffer whose mode only a run-time value tells:
    /// its octets, or their raw-byte characters when MULTIBYTE.
    #[must_use]
    pub fn from_raw(bytes: Vec<u8>, multibyte: bool) -> Self {
        let octets = BytePiece::from_raw(bytes);
        if multibyte {
            octets.into_raw_text().into()
        } else {
            octets.into()
        }
    }

    /// CHUNKS of a text whose mode is MULTIBYTE.
    pub(crate) fn from_chunks(chunks: Vec<Chunk>, multibyte: bool) -> Self {
        let body = PieceBody::from_chunks(chunks);
        if multibyte {
            Self::Text(TextPiece(body))
        } else {
            Self::Bytes(BytePiece(body))
        }
    }

    /// Join PIECES into one of the first's kind, sharing their chunk backings.
    ///
    /// # Errors
    /// `Error::Mode` for a piece that does not fit that kind.
    pub fn concat(pieces: impl IntoIterator<Item = Self>) -> Result<Self, Error> {
        let mut pieces = pieces.into_iter().peekable();
        let multibyte = pieces.peek().is_none_or(Self::is_multibyte);
        let mut chunks = Vec::new();
        for piece in pieces {
            if !piece.fits(multibyte) {
                return Err(Error::Mode);
            }
            piece.append_chunks(&mut chunks);
        }
        Ok(Self::from_chunks(chunks, multibyte))
    }

    /// Whether the payload is characters rather than octets.
    #[must_use]
    pub fn is_multibyte(&self) -> bool {
        matches!(self, Self::Text(_))
    }

    /// Whether a text of mode MULTIBYTE takes the payload as it is, in O(1).
    /// ASCII is stored alike in both.
    pub(crate) fn fits(&self, multibyte: bool) -> bool {
        self.is_ascii() || self.is_multibyte() == multibyte
    }

    /// The payload as characters, in O(1).
    ///
    /// # Errors
    /// `Error::Mode` for octets above 127.
    pub fn into_text(self) -> Result<TextPiece, Error> {
        match self {
            Self::Text(piece) => Ok(piece),
            Self::Bytes(piece) if piece.is_ascii() => Ok(TextPiece(piece.0)),
            Self::Bytes(_) => Err(Error::Mode),
        }
    }

    /// The payload as octets, in O(1).
    ///
    /// # Errors
    /// `Error::Mode` for characters above 127.
    pub fn into_bytes(self) -> Result<BytePiece, Error> {
        match self {
            Self::Bytes(piece) => Ok(piece),
            Self::Text(piece) if piece.is_ascii() => Ok(BytePiece(piece.0)),
            Self::Text(_) => Err(Error::Mode),
        }
    }
}

/// A text of a piece, multibyte or not as the piece is.
impl From<&Piece> for Text {
    fn from(piece: &Piece) -> Self {
        Self::from_tree(piece.to_tree(), piece.is_multibyte())
    }
}

impl Text {
    /// Whether this text takes PIECE as it is, in O(1).
    ///
    /// # Errors
    /// `Error::Mode` for a non-ASCII piece of the other kind.
    pub fn check_piece(&self, piece: &Piece) -> Result<(), Error> {
        if piece.fits(self.multibyte) {
            Ok(())
        } else {
            Err(Error::Mode)
        }
    }

    /// Append PIECE without coalescing its first chunk with the last one here.
    /// The caller bounds the complete text as for [`Self::new`].
    ///
    /// # Errors
    /// As in [`Self::check_piece`]; nothing changes then.
    pub fn append_piece(&mut self, piece: &Piece) -> Result<(), Error> {
        self.check_piece(piece)?;
        self.tree.append(piece.to_tree());
        Ok(())
    }
}
