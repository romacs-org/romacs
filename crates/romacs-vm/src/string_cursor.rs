//! A multibyte string's character/byte conversions, both ways, through its
//! two cursors (GNU's `string_char_to_byte` and `string_byte_to_char`): a
//! conversion starts from the nearest of the cursors, the start and the
//! end, and leaves its cursor there, so lookups at nearby offsets, as a walk
//! of the string's property runs makes, cost the characters stepped.
use super::LispString;
use crate::coordinates::CharOffset;

impl LispString {
    pub(crate) fn byte_offset(&self, c: CharOffset) -> Option<usize> {
        let target = c.0;
        if target > self.chars {
            return None;
        }
        if !self.is_multibyte() || self.is_ascii() {
            return Some(target);
        }
        let a = self.cursors[0].get();
        let z = self.cursors[1].get();
        let slot = usize::from(target.abs_diff(z.0) < target.abs_diff(a.0));
        let (mut character, mut byte) = self.cursors[slot].get();
        let distance = target.abs_diff(character);
        if target < distance {
            character = 0;
            byte = 0;
        }
        if self.chars - target < target.abs_diff(character) {
            character = self.chars;
            byte = self.bytes.len();
        }
        #[cfg(test)]
        self.scanned
            .set(self.scanned.get() + target.abs_diff(character));
        let bytes = &self.bytes;
        while character < target {
            byte += 1;
            while byte < bytes.len() && bytes[byte] & 0xc0 == 0x80 {
                byte += 1;
            }
            character += 1;
        }
        while character > target {
            byte -= 1;
            while bytes[byte] & 0xc0 == 0x80 {
                byte -= 1;
            }
            character -= 1;
        }
        self.cursors[slot].set((target, byte));
        Some(byte)
    }

    /// The character that begins at byte B (the length for the end): None
    /// past the end or inside a character. Counted from the cursor nearest
    /// B by bytes, the start or the end, and kept as that cursor, as
    /// `byte_offset` keeps the one it starts from.
    pub(crate) fn char_of_byte(&self, b: usize) -> Option<usize> {
        let bytes = &self.bytes;
        if b > bytes.len() {
            return None;
        }
        if !self.is_multibyte() || self.is_ascii() {
            return Some(b);
        }
        if bytes.get(b).is_some_and(|&byte| byte & 0xc0 == 0x80) {
            return None;
        }
        let a = self.cursors[0].get();
        let z = self.cursors[1].get();
        let slot = usize::from(b.abs_diff(z.1) < b.abs_diff(a.1));
        let (mut character, mut byte) = self.cursors[slot].get();
        if b < b.abs_diff(byte) {
            (character, byte) = (0, 0);
        }
        if bytes.len() - b < b.abs_diff(byte) {
            (character, byte) = (self.chars, bytes.len());
        }
        #[cfg(test)]
        self.scanned.set(self.scanned.get() + b.abs_diff(byte));
        let leads = |from: usize, to: usize| bytes[from..to].iter().filter(|&&byte| byte & 0xc0 != 0x80).count();
        let character = if byte <= b { character + leads(byte, b) } else { character - leads(b, byte) };
        self.cursors[slot].set((character, b));
        Some(character)
    }
}
