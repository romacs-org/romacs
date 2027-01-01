//! Romacs faces as plain data, and the merge redisplay paints with.
//!
//! The evaluator keeps faces in GNU's lface vectors. It chooses `defface` and
//! theme specs itself, and realises a face through this crate when something
//! shows it ([`LiveView`]).
//!
//! Lisp structure is converted to an acyclic, depth/size-bounded
//! [`BoundedDatum`] at every data boundary, so no cyclic input reaches the
//! merge, which is iterative.
//!
//! This crate depends on no evaluator and no layout engine. It holds no
//! Lisp handles: the moving collector has nothing here to trace.

#![forbid(unsafe_code)]

pub mod attr;
mod base;
pub mod datum;
pub mod registry;
pub mod remap;
pub mod spec;

pub use attr::{Attribute, Attrs, AttrsBuilder, Height, Slot, Value};
pub use base::Base;
pub use datum::{BoundedDatum, Datum, DatumError, LispGraph, NodeView};
pub use remap::{FaceRef, LiveView, Remap};
pub use spec::{FaceDef, FaceError};
