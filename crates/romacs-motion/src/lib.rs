//! Films: small looping pictures shown in text cells.
//!
//! A [`Film`] is a few columns wide and never changes. A copy of it keeps no
//! state: the picture it shows is a function of the time on its window's one
//! [`Grid`]. A [`Cast`] is the distinct films a row or a frame draws, however
//! many copies it has, and [`Cast::play`] says what each shows at a time and
//! when that next changes.
//!
//! A [`Trail`] is what is left behind of a box that jumps, along the one
//! set of curves ([`curve`]) everything that moves takes.
//!
//! Nothing here reads a clock, draws, or knows a buffer.

mod cast;
pub mod curve;
mod film;
mod grid;
mod print;
mod trail;

pub use cast::{Cast, Change, Play, Showing};
pub use film::{Cell, Film, Frame, MAX_CELL, MAX_FRAMES, MAX_SAMPLES, Refusal};
pub use grid::Grid;
pub use print::Print;
pub use trail::Trail;
