//! The Emacs internal character representation the matcher reads.
//!
//! `string_char` decodes a raw-byte lead leniently, as the matcher needs.
//!
//! GNU reference: `src/character.h`, `src/character.c`.

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

/// Maximum valid Emacs character code (0x3FFFFF).
pub const MAX_CHAR: u32 = 0x3F_FFFF;

/// Maximum 1-byte (ASCII) Emacs character code (0x7F).
pub const MAX_1_BYTE_CHAR: u32 = 0x7F;

/// Maximum 2-byte Emacs character code (0x7FF).
pub const MAX_2_BYTE_CHAR: u32 = 0x7FF;

/// Maximum 3-byte Emacs character code (0xFFFF).
pub const MAX_3_BYTE_CHAR: u32 = 0xFFFF;

/// Maximum 4-byte Emacs character code (0x1FFFFF).
pub const MAX_4_BYTE_CHAR: u32 = 0x1F_FFFF;

/// Maximum 5-byte encoded character (0x3FFF7F).
/// Characters above this (0x3FFF80..0x3FFFFF) are raw-byte ("eight-bit") characters.
pub const MAX_5_BYTE_CHAR: u32 = 0x3F_FF7F;

/// Maximum bytes needed to encode any Emacs character in multibyte form.
pub const MAX_MULTIBYTE_LENGTH: usize = 5;

/// Maximum leading byte of a multibyte Emacs character form (0xF8).
/// Note: this must be updated if `MAX_CHAR` is ever increased.
pub const MAX_MULTIBYTE_LEADING_CODE: u8 = 0xF8;

/// Start of the raw-byte character range.
pub const BYTE8_OFFSET: u32 = 0x3F_FF00;

// ---------------------------------------------------------------------------
// Raw-byte predicates and converters
// ---------------------------------------------------------------------------

/// Return `true` if `c` is a raw-byte ("eight-bit") character,
/// i.e. in the range 0x3FFF80..0x3FFFFF.
#[inline]
#[must_use]
pub fn char_byte8_p(c: u32) -> bool {
    c > MAX_5_BYTE_CHAR
}

/// Strict conversion of a raw byte to its eight-bit Emacs character code.
///
/// Always returns `byte + 0x3FFF00`, even for ASCII bytes 0x00..0x7F (the
/// result is then in the eight-bit range, *not* an ASCII char). This mirrors
/// GNU `BYTE8_TO_CHAR` exactly.
///
/// For "make this byte a character, treating ASCII as ASCII", use
/// [`unibyte_to_char`] instead.
#[inline]
#[must_use]
pub fn byte8_to_char(byte: u8) -> u32 {
    u32::from(byte) + BYTE8_OFFSET
}

/// Convert a unibyte byte (0x00..0xFF) to its multibyte character code.
///
/// For ASCII bytes (0x00..0x7F) the result is the byte itself; for high
/// bytes (0x80..0xFF) the result is the corresponding eight-bit raw-byte
/// character (`byte + 0x3FFF00`). This mirrors GNU `UNIBYTE_TO_CHAR`.
#[inline]
#[must_use]
pub fn unibyte_to_char(byte: u8) -> u32 {
    if byte < 0x80 {
        u32::from(byte)
    } else {
        byte8_to_char(byte)
    }
}

/// Convert a raw-byte character code back to its byte value.
///
/// The caller must ensure `c` is a raw-byte character (i.e. `char_byte8_p(c)`
/// is true). For ASCII-range characters this also works (returns low byte).
/// In debug builds, asserts that `c` is either ASCII or a byte8 character to
/// catch silent low-byte truncation of unrelated multibyte characters.
#[inline]
#[must_use]
pub fn char_to_byte8(c: u32) -> u8 {
    debug_assert!(
        c < 0x80 || char_byte8_p(c),
        "char_to_byte8 called on non-byte8 non-ASCII char {c:#x}"
    );
    // BYTE8_OFFSET has a zero low byte. ASCII and byte8 both carry
    // the unibyte value in the low eight bits.
    (c & 0xFF) as u8
}

/// Return the leading code of the multibyte form of `c`.
///
/// Mirrors GNU `CHAR_LEADING_CODE`.
#[inline]
#[must_use]
pub fn char_leading_code(c: u32) -> u8 {
    if c <= MAX_1_BYTE_CHAR {
        char_to_byte8(c)
    } else if c <= MAX_2_BYTE_CHAR {
        0xC0 | ((c >> 6) & 0x1F) as u8
    } else if c <= MAX_3_BYTE_CHAR {
        0xE0 | ((c >> 12) & 0x0F) as u8
    } else if c <= MAX_4_BYTE_CHAR {
        0xF0 | ((c >> 18) & 0x07) as u8
    } else if c <= MAX_5_BYTE_CHAR {
        0xF8
    } else {
        // Raw byte: overlong 2-byte lead (0xC0 or 0xC1).
        0xC0 | ((c >> 6) & 0x01) as u8
    }
}

/// Encode character `c` into `buf` and return the number of bytes written.
///
/// `buf` must be at least [`MAX_MULTIBYTE_LENGTH`] bytes long.
/// This mirrors GNU `char_string` (character.c:101) for the text a pattern
/// holds, which never carries keyboard modifier bits.  `c` must be in
/// `0..=MAX_CHAR`; out-of-range values panic in debug builds.
pub fn char_string(c: u32, buf: &mut [u8]) -> usize {
    usize::from(encode_char(c, buf))
}

/// Encode one character for an Exactn instruction's one-byte count.
pub(crate) fn encode_char(c: u32, buf: &mut [u8]) -> u8 {
    debug_assert!(c <= MAX_CHAR, "char_string: invalid character 0x{c:X}");
    let lead = char_leading_code(c);
    buf[0] = lead;
    // Raw byte8 characters use the overlong two-byte form C0/C1.
    let len = match lead {
        0..=0x7F => 1,
        0xC0..=0xDF => 2,
        0xE0..=0xEF => 3,
        0xF0..=0xF7 => 4,
        _ => 5,
    };
    let mut bits = c;
    for byte in buf[1..usize::from(len)].iter_mut().rev() {
        *byte = 0x80 | (bits & 0x3F) as u8;
        bits >>= 6;
    }
    len
}

/// Return `true` if `lead` is the start of a raw-byte overlong sequence.
///
/// Raw bytes are encoded as `[0xC0, 0x80..0xBF]` or `[0xC1, 0x80..0xBF]`,
/// which are the overlong representations of U+0000..U+007F and U+0040..U+007F
/// respectively. In Emacs encoding these represent raw bytes 0x80..0xFF.
#[inline]
#[must_use]
pub fn is_raw_byte_lead(lead: u8) -> bool {
    lead == 0xC0 || lead == 0xC1
}

/// Decode one character from `bytes`, returning `(char_code, bytes_consumed)`.
///
/// This mirrors GNU `STRING_CHAR_AND_LENGTH`. The input must be a valid Emacs
/// multibyte sequence (no bounds checking on continuation bytes beyond what the
/// lead byte promises).
#[must_use]
pub fn string_char(bytes: &[u8]) -> (u32, usize) {
    debug_assert!(!bytes.is_empty());
    let b0 = bytes[0];

    if b0 < 0x80 {
        // ASCII
        (u32::from(b0), 1)
    } else if is_raw_byte_lead(b0) && bytes.len() >= 2 && (bytes[1] & 0xC0) == 0x80 {
        // Raw-byte overlong: 2 bytes → eight-bit character.
        let raw = ((b0 & 0x01) << 6) | (bytes[1] & 0x3F);
        (byte8_to_char(raw | 0x80), 2)
    } else if b0 < 0xE0 && bytes.len() >= 2 && (bytes[1] & 0xC0) == 0x80 {
        // 2-byte standard UTF-8
        let c = ((u32::from(b0) & 0x1F) << 6) | (u32::from(bytes[1]) & 0x3F);
        (c, 2)
    } else if b0 < 0xF0
        && bytes.len() >= 3
        && (bytes[1] & 0xC0) == 0x80
        && (bytes[2] & 0xC0) == 0x80
    {
        // 3-byte
        let c = ((u32::from(b0) & 0x0F) << 12)
            | ((u32::from(bytes[1]) & 0x3F) << 6)
            | (u32::from(bytes[2]) & 0x3F);
        (c, 3)
    } else if b0 < 0xF8
        && bytes.len() >= 4
        && (bytes[1] & 0xC0) == 0x80
        && (bytes[2] & 0xC0) == 0x80
        && (bytes[3] & 0xC0) == 0x80
    {
        // 4-byte
        let c = ((u32::from(b0) & 0x07) << 18)
            | ((u32::from(bytes[1]) & 0x3F) << 12)
            | ((u32::from(bytes[2]) & 0x3F) << 6)
            | (u32::from(bytes[3]) & 0x3F);
        (c, 4)
    } else if b0 == 0xF8
        && bytes.len() >= 5
        && (bytes[1] & 0xC0) == 0x80
        && (bytes[2] & 0xC0) == 0x80
        && (bytes[3] & 0xC0) == 0x80
        && (bytes[4] & 0xC0) == 0x80
    {
        // 5-byte (F8 lead, Emacs extension)
        let c = ((u32::from(bytes[1]) & 0x3F) << 18)
            | ((u32::from(bytes[2]) & 0x3F) << 12)
            | ((u32::from(bytes[3]) & 0x3F) << 6)
            | (u32::from(bytes[4]) & 0x3F);
        (c, 5)
    } else {
        // Invalid or truncated sequence — treat lead byte as raw byte
        (byte8_to_char(b0), 1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn internal_encoding_round_trips_at_each_width_and_byte8() {
        for code in [
            0,
            MAX_1_BYTE_CHAR,
            0x80,
            MAX_2_BYTE_CHAR,
            0x800,
            0xD800,
            MAX_3_BYTE_CHAR,
            0x1_0000,
            MAX_4_BYTE_CHAR,
            0x20_0000,
            MAX_5_BYTE_CHAR,
            MAX_5_BYTE_CHAR + 1,
            MAX_CHAR,
        ] {
            let mut buf = [0; MAX_MULTIBYTE_LENGTH];
            let len = char_string(code, &mut buf);
            assert_eq!(string_char(&buf[..len]), (code, len));
        }
        for byte in u8::MIN..=u8::MAX {
            let ch = unibyte_to_char(byte);
            assert_eq!(char_to_byte8(ch), byte);
        }
    }
}
