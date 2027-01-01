//! The ways on from an instruction (I3 in `threaded/audited.rs`): the next
//! one, for any handler, and its branch, for a branching op's alone. No step
//! takes a distance from its caller. The arithmetic itself is safe, but
//! `audited::call` and `Next::into_lend` rest on where it lands: each step
//! below says why that is an instruction of the same code, validated or the
//! static `K_CODE`. The register an unless tests is here too, beside its branch.
use super::{Branch, Map, Next, Pc, Unless, UnlessWide, Wide};
use std::marker::PhantomData;

impl<'f, K> Pc<'f, K> {
    /// The following instruction. I3: there is one, as validated code ends in
    /// the terminator, whose Pc no typed handler is handed, and the one typed
    /// instruction of `K_CODE`, [2], is not its last.
    #[inline]
    pub(in super::super) fn next(self) -> Next<'f> {
        Next(self.0.wrapping_add(1), PhantomData)
    }
}

/// `branch` for each KIND, whose handlers validation installs for a branching
/// op alone (`code::install_typed`) and `K_CODE` not at all. Not a trait, which
/// a handler could implement for a kind of its own.
macro_rules! branching {
    ($($kind:ident),* $(,)?) => {$(
        impl<'f> Pc<'f, $kind> {
            /// This instruction's branch target. I3: validation gave this
            /// op its distance (`Inst::branch`), and only once `code::branch`
            /// had proved that it lands in the code.
            #[inline]
            pub(in super::super) fn branch(self) -> Next<'f> {
                Next(self.0.wrapping_offset(self.inst().branch() as isize), PhantomData)
            }
        }
    )*};
}
branching!(Branch, Map, Unless, UnlessWide);

impl Pc<'_, Unless> {
    /// The register tested, a byte as `Bytes`' are.
    #[inline]
    pub(in super::super) fn a(self) -> usize {
        (self.inst().a & 0xff) as usize
    }
}

impl<'f> Pc<'f, UnlessWide> {
    /// The register tested, a full operand as `Wides`' are.
    #[inline]
    pub(in super::super) fn wide_a(self) -> Wide<'f> {
        Wide(self.inst().a as usize, PhantomData)
    }
}
