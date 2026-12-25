//! Cyclic Lisp input is rejected at conversion, never guarded in the merge.
//!
//! GNU 32.0.50, `-Q --batch`, live:
//! * a circular face-ref list and a plist whose `:inherit` is itself both
//!   crash `face-attributes-as-vector` with SIGSEGV (exit 139), because
//!   `merge_face_ref` recurses in C without consulting `max-lisp-eval-depth`;
//! * a plist with a circular tail hangs it (killed after 8 s, exit 137).

mod common;

use common::*;
use romacs_face::{Datum, DatumError};

#[test]
fn circular_face_ref_list_is_rejected_at_conversion() {
    // GNU: (let ((l (list 'bold))) (setcdr l l) (face-attributes-as-vector l)) => SIGSEGV
    let mut h = Heap::default();
    let bold = h.atom(Datum::symbol("bold"));
    let l = h.list(&[bold]);
    h.set_cdr(l, l);
    assert_eq!(
        Datum::from_graph(&h, l),
        Err(DatumError::Circular("a list's tail returns to itself"))
    );
}

#[test]
fn circular_inherit_plist_is_rejected_at_conversion() {
    // GNU: (let ((p (list :inherit nil))) (setcar (cdr p) p) (face-attributes-as-vector p)) => SIGSEGV
    let mut h = Heap::default();
    let kw = h.atom(Datum::symbol(":inherit"));
    let nil = h.nil();
    let p = h.list(&[kw, nil]);
    let second = h.cdr(p);
    h.set_car(second, p);
    assert_eq!(
        Datum::from_graph(&h, p),
        Err(DatumError::Circular("a list contains itself"))
    );
}

#[test]
fn circular_plist_tail_is_rejected_at_conversion() {
    // GNU: (let ((p (list :foreground "red"))) (setcdr (cdr p) p) ...) => hangs
    let mut h = Heap::default();
    let kw = h.atom(Datum::symbol(":foreground"));
    let red = h.atom(Datum::string("red"));
    let p = h.list(&[kw, red]);
    let second = h.cdr(p);
    h.set_cdr(second, p);
    let err = Datum::from_graph(&h, p).unwrap_err();
    assert!(matches!(err, DatumError::Circular(_)), "{err}");
    assert_eq!(
        err.to_string(),
        "circular list structure in face spec (a list's tail returns to itself)"
    );
}

#[test]
fn shared_acyclic_structure_is_not_a_cycle() {
    // The same sublist reached twice is a DAG, which GNU and romacs accept.
    let mut h = Heap::default();
    let bold = h.atom(Datum::symbol("bold"));
    let shared = h.list(&[bold]);
    let outer = h.list(&[shared, shared]);
    assert_eq!(
        Datum::from_graph(&h, outer),
        Ok((*d("((bold) (bold))")).clone())
    );
}

#[test]
fn nested_dotted_lists_obey_the_same_graph_and_reader_limit() {
    let mut heap = Heap::default();
    let tail = heap.atom(Datum::symbol("tail"));
    let mut node = heap.atom(Datum::symbol("head"));
    let mut text = "head".to_owned();
    for _ in 0..romacs_face::datum::MAX_DEPTH {
        node = heap.cons(node, tail);
        text = format!("({text} . tail)");
    }
    let graph = Datum::from_graph(&heap, node).unwrap();
    assert_eq!(graph, Datum::parse(&text).unwrap());
    assert_eq!(graph.to_lisp(), text);
    let too_deep = heap.list(&[node]);
    assert_eq!(Datum::from_graph(&heap, too_deep), Err(DatumError::TooDeep));
    assert_eq!(Datum::parse(&format!("'{text}")), Err(DatumError::TooDeep));
}

#[test]
fn printed_dots_require_one_tail_and_splice_lists() {
    assert_eq!(d("(a . (b . c))"), d("(a b . c)"));
    assert_eq!(d("(a . (b . nil))"), d("(a b)"));
    assert_eq!(d("(a . 'b)"), d("(a quote b)"));
    for (text, offset, message) in [
        ("(. a)", 2, "misplaced dot"),
        ("(a . .)", 6, "misplaced dot"),
        ("(a .)", 5, "dot without tail"),
        ("(a . b c)", 8, "element after tail"),
    ] {
        assert_eq!(Datum::parse(text), Err(DatumError::Syntax(offset, message)));
    }
}

#[test]
fn deep_and_long_structure_is_bounded_without_recursion() {
    let result = on_small_stack(|| {
        let mut h = Heap::default();
        // 200k levels of nesting would overflow a 128 KiB stack in any
        // recursive walk; the conversion must refuse it iteratively.
        let mut node = h.nil();
        for _ in 0..200_000 {
            node = h.list(&[node]);
        }
        let deep = Datum::from_graph(&h, node);
        // A 2M-element flat list exceeds the size bound.
        let x = h.atom(Datum::Int(1));
        let mut tail = h.nil();
        for _ in 0..2_000_000 {
            tail = h.cons(x, tail);
        }
        (deep, Datum::from_graph(&h, tail))
    });
    assert_eq!(
        result,
        (Err(DatumError::TooDeep), Err(DatumError::TooLarge))
    );
}
