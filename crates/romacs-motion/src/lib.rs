//! Films: small looping pictures shown in text cells.
//!
//! A [`Film`] is a few columns wide and never changes. A copy of it keeps no
//! state: the picture it shows is a function of the time on its window's one
//! [`Grid`]. A [`Cast`] is the distinct films a row or a frame draws, however
//! many copies it has, and [`Cast::play`] says what each shows at a time and
//! when that next changes.
//!
//! What moves along a curve takes one of [`curve`].
//!
//! Nothing here reads a clock, draws, or knows a buffer.

mod cast;
pub mod curve;
mod film;
mod grid;
mod print;
mod stroke;

pub use cast::{Cast, Change, Play, Showing};
pub use film::{Cell, Film, Frame, MAX_CELL, MAX_FRAMES, MAX_SAMPLES, Refusal, Sketch};
pub use grid::Grid;
pub use print::Print;
pub use stroke::{MAX_POINTS, Point, Stroke};
