//! The host-facing side of case folding and of pattern text.
//!
//! The engine never holds a host object.  A case-canon table reaches it as a
//! [`CaseTable`] trait object that the host implements; a pattern reaches it
//! as [`EmacsText`] (bytes plus multibyteness).  Neither trait mentions a
//! Lisp value, so nothing the engine stores can be a stale handle into a
//! moving heap: a host whose table object moves keeps that object in its own
//! implementation and traces it itself.

/// A host case-canon table: GNU's `case-canon-table` as read through
/// `RE_TRANSLATE` (regex-emacs.c, `TRANSLATE`).
///
/// [`crate::CaseTranslation`] keeps what it reads, so entries must not change.
///
/// `Send + Sync`: a compiled pattern holds its table, and the host's VM, with
/// its pattern cache, may move to another thread.
pub trait CaseTable: std::fmt::Debug + Send + Sync {
    /// The canonical (case-folded) form of character code `c`
    /// (GNU `translate_char` on the canon table).
    fn translate(&self, c: u32) -> u32;
}

/// Text in Emacs's internal representation: the bytes of a string or buffer
/// span, and whether they are multibyte (GNU's internal UTF-8 superset, see
/// [`crate::emacs_char`]) or unibyte (one raw byte per character).
pub trait EmacsText {
    /// The text's bytes in internal representation.
    fn emacs_bytes(&self) -> &[u8];
    /// Whether [`Self::emacs_bytes`] is multibyte.
    fn is_multibyte(&self) -> bool;
}

/// A borrowed [`EmacsText`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EmacsStr<'a> {
    bytes: &'a [u8],
    multibyte: bool,
}

impl<'a> EmacsStr<'a> {
    /// `bytes` as multibyte text.
    #[must_use]
    pub fn multibyte(bytes: &'a [u8]) -> Self {
        Self {
            bytes,
            multibyte: true,
        }
    }

    /// `bytes` as unibyte text.
    #[must_use]
    pub fn unibyte(bytes: &'a [u8]) -> Self {
        Self {
            bytes,
            multibyte: false,
        }
    }

    /// `bytes` with the given multibyteness.
    #[must_use]
    pub fn new(bytes: &'a [u8], multibyte: bool) -> Self {
        Self { bytes, multibyte }
    }
}

impl EmacsText for EmacsStr<'_> {
    fn emacs_bytes(&self) -> &[u8] {
        self.bytes
    }

    fn is_multibyte(&self) -> bool {
        self.multibyte
    }
}

/// What a search that ignores case takes CODE for: its lower case, or for a
/// small letter that shares its capital with another, as final sigma does with
/// sigma, that other one. The standard case table's canonical characters.
pub(crate) fn canonical_code(code: u32) -> u32 {
    match code {
        0xb5 => 0x3bc,
        0x345 | 0x1fbe => 0x3b9,
        0x3c2 => 0x3c3,
        0x3d0 => 0x3b2,
        0x3d1 => 0x3b8,
        0x3d5 => 0x3c6,
        0x3d6 => 0x3c0,
        0x3f0 => 0x3ba,
        0x3f1 => 0x3c1,
        0x3f5 => 0x3b5,
        0x1c80 => 0x432,
        0x1c81 => 0x434,
        0x1c82 => 0x43e,
        0x1c83 => 0x441,
        0x1c84 | 0x1c85 => 0x442,
        0x1c86 => 0x44a,
        0x1c87 => 0x463,
        0x1c88 => 0xa64b,
        0x1e9b => 0x1e61,
        // Dotted I and the Kelvin sign are no capital of an ASCII letter.
        0x130 | 0x212a => code,
        _ => char::from_u32(code).and_then(|c| c.to_lowercase().next()).map_or(code, u32::from),
    }
}
