//! GNU editfns.c transpose-regions: `modify_text`'s bracket over the span
//! from the first region's start to the second's end, the swap after its
//! hooks, and one after-change over the span, whose length stays.
use super::change::{self, Resume, position};
use super::{Leaf, Next, Step, Value};

// Registers between the steps:
//   [LEAVE-MARKERS, S1, E1, S2, E2, A1, B1, A2, B2]
// S1..E2 are the regions in buffer order and A1..B2 as given, each
// validated before the hooks ran.
defsubr! { name = "transpose-regions", gnu = "editfns.c:4539", effect = Global,
fn transpose_regions(cx, startr1: Value, endr1: Value, startr2: Value, endr2: Value; optional leave_markers: Value) -> Next {
    let Some((args, span)) = cx.transpose_regions_span(startr1, endr1, startr2, endr2)? else { return Ok(Step::Done(Value::NIL)) };
    let (start, end) = (span[0], span[3]);
    let prepared = cx.prepare_change(start, end)?;
    let mut caller = vec![leave_markers];
    caller.extend(span.into_iter().chain(args).map(Value::expect_fixnum));
    change::before_then(cx, start, end, None, &prepared, Resume::TransposeSwap, &caller)
}}

/// The before entry's continuation: [PRESERVE, OVERLAYS, REGISTERS..].
pub(super) fn swap(cx: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next {
    let (overlays, leave_markers) = (resumed[1], resumed[2] != Value::NIL);
    let mut at = [0; 8];
    for (at, &register) in at.iter_mut().zip(&resumed[3..]) { *at = position(register)?; }
    let [s1, e1, s2, e2, a1, b1, a2, b2] = at;
    cx.modify_text_tail(s1, e2, false)?;
    cx.transpose_regions_swap([a1, b1, a2, b2], [s1, e1, s2, e2], leave_markers)?;
    change::after_then(cx, s1, e2, e2 - s1, overlays, Resume::Nil, &[])
}
