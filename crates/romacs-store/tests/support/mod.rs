//! A Lisp value stand-in and op builders for the store's tests.

use romacs_store::{Insert, Op, TextPiece, Value};

/// nil or a number.
#[derive(Clone, Debug, PartialEq)]
pub enum V {
    Nil,
    N(u32),
}

impl Value for V {
    fn is_nil(&self) -> bool {
        *self == V::Nil
    }
}

/// An insertion of S at AT that leaves point alone unless it is there.
pub fn insert(at: usize, s: &str) -> Op<V> {
    Op::Insert(Insert {
        at,
        piece: TextPiece::plain(s).into(),
        props: vec![].into(),
        before_markers: false,
        moves_point: false,
    })
}

/// The buffer's whole text (UTF-8).
pub fn text(b: &romacs_store::Buffer<V>) -> String {
    b.text()
        .contiguous(0..b.text().len_bytes())
        .expect("valid range")
        .expect("utf8")
        .into_owned()
}
