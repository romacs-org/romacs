//! Films: small looping pictures shown in text cells.
//!
//! A [`Film`] is a few columns wide and never changes. A copy of it keeps no
//! state: the picture it shows is a function of the time on its window's one
//! [`Grid`]. A [`Cast`] is the distinct films a row or a frame draws, however
//! many copies it has, and [`Cast::play`] says what each shows at a time and
//! when that next changes.
//!
//! [`curve`] holds the one set of curves everything that moves takes.
//!
//! Nothing here reads a clock, draws, or knows a buffer.

mod cast;
pub mod curve;
mod film;
mod grid;
mod print;

pub use cast::{Cast, Play, Showing};
pub use film::{Cell, Film, Frame, MAX_CELL, MAX_FRAMES, MAX_SAMPLES, Refusal};
pub use grid::Grid;
pub use print::Print;
