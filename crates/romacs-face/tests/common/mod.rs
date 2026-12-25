//! Shared helpers for romacs-face integration tests.
#![allow(dead_code)]

use romacs_face::{
    Attribute, Attrs, BoundedDatum, Datum, Height, LispGraph, NodeView, Slot, Value,
};

pub fn symbol(d: &Datum) -> &str {
    d.as_symbol().unwrap_or_else(|| panic!("not a symbol: {d}"))
}

/// A slot as the Lisp value GNU's `face-attribute` would return.
pub fn slot_datum(slot: &Slot) -> Datum {
    match slot {
        Slot::Unspecified => Datum::symbol("unspecified"),
        Slot::Reset => Datum::symbol("reset"),
        Slot::Set(v) => value_datum(v),
    }
}

fn value_datum(value: &Value) -> Datum {
    match value {
        Value::Str(s) => Datum::Str(s.clone()),
        Value::Symbol(s) => Datum::Symbol(s.clone()),
        Value::Height(Height::Absolute(i)) | Value::Int(i) => Datum::Int(*i),
        Value::Height(Height::Relative(f)) => Datum::Float(*f),
        Value::Bool(true) => Datum::T,
        Value::Bool(false) => Datum::Nil,
        Value::Structured(d) => (**d).clone(),
    }
}

pub fn attrs_get(attrs: &Attrs, a: Attribute) -> Datum {
    slot_datum(attrs.get(a))
}

/// A toy Lisp heap of cons cells and atoms with real identity, so tests can
/// build the circular structures GNU crashes or hangs on.
#[derive(Default)]
pub struct Heap {
    pub nodes: Vec<HeapNode>,
}

#[derive(Clone)]
pub enum HeapNode {
    Atom(Datum),
    Cons(usize, usize),
}

impl Heap {
    pub fn atom(&mut self, d: Datum) -> usize {
        self.nodes.push(HeapNode::Atom(d));
        self.nodes.len() - 1
    }
    pub fn cons(&mut self, car: usize, cdr: usize) -> usize {
        self.nodes.push(HeapNode::Cons(car, cdr));
        self.nodes.len() - 1
    }
    pub fn nil(&mut self) -> usize {
        self.atom(Datum::Nil)
    }
    /// A proper list of existing nodes.
    pub fn list(&mut self, items: &[usize]) -> usize {
        let mut tail = self.nil();
        for &i in items.iter().rev() {
            tail = self.cons(i, tail);
        }
        tail
    }
    pub fn set_car(&mut self, cell: usize, car: usize) {
        let HeapNode::Cons(_, cdr) = self.nodes[cell] else {
            panic!("not a cons")
        };
        self.nodes[cell] = HeapNode::Cons(car, cdr);
    }
    pub fn set_cdr(&mut self, cell: usize, cdr: usize) {
        let HeapNode::Cons(car, _) = self.nodes[cell] else {
            panic!("not a cons")
        };
        self.nodes[cell] = HeapNode::Cons(car, cdr);
    }
    pub fn cdr(&self, cell: usize) -> usize {
        let HeapNode::Cons(_, cdr) = self.nodes[cell] else {
            panic!("not a cons")
        };
        cdr
    }
}

impl LispGraph for Heap {
    type Node = usize;
    fn view(&self, node: usize) -> NodeView<'_, usize> {
        match &self.nodes[node] {
            HeapNode::Cons(a, d) => NodeView::Cons(*a, *d),
            HeapNode::Atom(Datum::Nil) => NodeView::Nil,
            HeapNode::Atom(Datum::T) => NodeView::T,
            HeapNode::Atom(Datum::Int(i)) => NodeView::Int(*i),
            HeapNode::Atom(Datum::Float(f)) => NodeView::Float(*f),
            HeapNode::Atom(Datum::Str(s)) => NodeView::Str(s),
            HeapNode::Atom(Datum::Symbol(s)) => NodeView::Symbol(s),
            HeapNode::Atom(_) => NodeView::Other("compound atom"),
        }
    }
}

/// Run F on a thread with a deliberately small stack: anything recursive in
/// the size of its input overflows it and aborts the test binary.
pub fn on_small_stack<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> T {
    std::thread::Builder::new()
        .stack_size(128 * 1024)
        .spawn(f)
        .expect("spawn")
        .join()
        .expect("join")
}

pub fn d(text: &str) -> BoundedDatum {
    BoundedDatum::parse(text).unwrap_or_else(|e| panic!("{text}: {e}"))
}
