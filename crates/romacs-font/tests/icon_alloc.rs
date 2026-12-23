//! An icon resolved before is found again without allocating, whichever
//! family the request beside it names.
#[path = "../../romacs-vm/tests/support/counting_alloc.rs"]
mod counting_alloc;

use counting_alloc::{Counting, measure};
use romacs_font::{FontRequest, FontResolver};

#[global_allocator]
static ALLOC: Counting = Counting;

#[test]
fn a_warm_icon_lookup_allocates_nothing() {
    let mut resolver = FontResolver::new().unwrap();
    let request = FontRequest::new("a family of the text around it", 16.0);
    let first = resolver.resolve_sole("monospace", &request, 'A').unwrap().clone();
    let (same, allocated, ..) = measure(|| {
        (0..100).all(|_| resolver.resolve_sole("monospace", &request, 'A').is_ok_and(|found| found.glyph == first.glyph && found.font.id == first.font.id))
    });
    assert!(same);
    assert_eq!(allocated, 0, "allocations in 100 lookups");
}
