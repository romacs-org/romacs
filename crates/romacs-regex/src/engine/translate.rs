//! Case folding: the translation a case-insensitive pattern compiles and
//! matches with.
//!
//! GNU: `RE_TRANSLATE` and `TRANSLATE` in regex-emacs.c, over the buffer's
//! case canon table (casetab.c).

use crate::case_table::{CaseTable, canonical_code};
use std::cell::Cell;
use std::sync::Arc;

#[derive(Clone, Debug)]
pub struct CaseTranslation {
    /// Translations of codes 0..256, each asked of a host table on first
    /// use: a search examines a handful, and many build a translation.
    byte: [Cell<u32>; 256],
    /// The host's table; `None` is the standard one.
    pub(crate) table: Option<Arc<dyn CaseTable>>,
}

/// A slot of `CaseTranslation::byte` not asked for yet. No character code
/// is this large.
const UNFILLED: u32 = u32::MAX;

impl CaseTranslation {
    #[must_use]
    pub fn standard() -> Self {
        // A constant, folded once per thread: a case-insensitive pattern
        // may be compiled for every search.
        thread_local! {
            static STANDARD: [u32; 256] = {
                let mut byte = [0; 256];
                for (code, slot) in (0..).zip(&mut byte) { *slot = canonical_code(code); }
                byte
            };
        }
        // A copy loop, not `from_fn': its closure, called out of line for
        // each byte, cost more than many searches that build this.
        let byte = [const { Cell::new(0) }; 256];
        STANDARD.with(|standard| byte.iter().zip(standard).for_each(|(slot, &code)| slot.set(code)));
        Self { byte, table: None }
    }

    /// The translation of a host's TABLE.
    pub fn from_case_table(table: Arc<dyn CaseTable>) -> Self {
        Self { byte: [const { Cell::new(UNFILLED) }; 256], table: Some(table) }
    }

    /// Inline for the codes below 256, which the matcher asks for constantly.
    #[inline]
    pub fn translate(&self, c: u32) -> u32 {
        let Some(slot) = self.byte.get(c as usize) else { return self.look_up(c) };
        if slot.get() == UNFILLED { slot.set(self.look_up(c)); }
        slot.get()
    }

    #[inline(never)]
    fn look_up(&self, c: u32) -> u32 {
        self.table.as_ref().map_or_else(|| canonical_code(c), |table| table.translate(c))
    }

    /// The standard canonicalization of code C: what [`Self::standard`]
    /// translates it to.
    #[must_use]
    pub fn canonicalize_char(c: u32) -> u32 {
        canonical_code(c)
    }
}

/// C, folded when the pattern folds.
#[inline]
pub(crate) fn re_tr(translate: Option<&CaseTranslation>, c: u32) -> u32 {
    translate.map_or(c, |table| table.translate(c))
}
