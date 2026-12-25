//! Every integration test of this package in one executable, linked once: the
//! test `NAME` of `tests/FILE.rs` is `FILE::NAME`, and `cargo test --test all
//! -- FILE::` runs one file. A new file adds its line here, which
//! `tools/lib/test_modules.py` holds to the directory.

pub mod support;
#[path = "../../romacs-vm/tests/support/own_test.rs"]
mod own_test;

mod blocks;
mod catalog_reload;
mod cells;
mod child_frames;
mod cursor;
mod emoji;
mod films;
mod frame_ids;
mod fringe;
mod glyphless;
mod hscroll;
mod ink;
mod layout;
mod mode_line;
mod text_animation;
mod window_tree;
