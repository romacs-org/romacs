//! What a row starts with that is not its text (`line-prefix`, `wrap-prefix`).
use crate::{FaceHandle, StretchWidth};
use std::ops::Range;

/// Decoration immediately before the first buffer glyph of a row.
/// Prefixes occupy pixels but have no byte or cursor position of their own.
#[derive(Clone, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub enum Prefix {
    Text(Vec<(char, FaceHandle)>),
    Space(StretchWidth),
}

/// Ordered disjoint display byte ranges. The final range can include
/// the position after the last byte for an empty last line.
#[derive(Clone, Debug, PartialEq, Eq, romacs_snapshot::Snapshot)]
pub struct PrefixRun {
    pub bytes: Range<usize>,
    pub line: Option<std::sync::Arc<Prefix>>,
    pub wrap: Option<std::sync::Arc<Prefix>>,
}
