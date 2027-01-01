// A branch taken by a handler whose instruction has none: those bits are
// half of a constant's Value (`Bytes`, `Wides`) or a call's argument count
// (`Prim`), so the step would leave the code.
include!("../support.rs");

#[forbid(unsafe_code)]
mod misuse {
    use crate::audited::{go, Bytes, Hot, Pc, Prim, Regs, Wides};
    use crate::Value;

    pub(super) fn body<'f>(e: Hot<'f, '_, '_>, r: Regs<'f>, pc: Pc<'f, Bytes>) -> Value {
        go(e, r, pc.branch())
    }
    fn wide<'f>(e: Hot<'f, '_, '_>, r: Regs<'f>, pc: Pc<'f, Wides>) -> Value {
        go(e, r, pc.branch())
    }
    fn call<'f>(e: Hot<'f, '_, '_>, r: Regs<'f>, pc: Pc<'f, Prim>) -> Value {
        go(e, r, pc.branch())
    }
}
