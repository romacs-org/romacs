//! HTML and XML trees for the editor. The VM converts nodes to Lisp only
//! after parsing, with the same representation for both readers.

mod html;
mod html_entities;
mod xml;

use std::collections::HashSet;

pub use html::parse as parse_html;
pub use xml::{Read, parse_document as parse_xml, read_first_element};

/// One node in document order. XML preserves CDATA boundaries and nodes
/// that map to nil (processing instructions, doctypes and entity references).
#[derive(Debug, PartialEq)]
pub enum Node {
    Element { name: String, attrs: Vec<(String, String)>, children: Vec<Node> },
    Text(String),
    Cdata(String),
    Comment(String),
    Other,
}

/// The caller's stop callback ended a read, which made nothing.
#[derive(Debug, PartialEq, Eq)]
pub struct Stopped;

/// Steps between two asks of the stop callback: a step is a tag, a
/// reference or as short a piece of the text.
const STRIDE: u32 = 1024;

/// A read's stop callback, asked every `STRIDE` steps.
struct Probe<'s> {
    stop: &'s mut dyn FnMut() -> bool,
    steps: u32,
}

impl<'s> Probe<'s> {
    fn new(stop: &'s mut dyn FnMut() -> bool) -> Self {
        Self { stop, steps: 0 }
    }

    fn step(&mut self) -> Result<(), Stopped> {
        self.steps += 1;
        if self.steps < STRIDE { return Ok(()); }
        self.steps = 0;
        if (self.stop)() { Err(Stopped) } else { Ok(()) }
    }
}

/// A start tag's attributes in source order, for a reader that allows a
/// name once: a scan of the names in small tags, a hash set past eight, so
/// large tags stay O(A).
#[derive(Default)]
struct AttrSet {
    items: Vec<(String, String)>,
    /// Every name, once there are more than eight.
    seen: HashSet<String>,
}

impl AttrSet {
    fn contains(&self, name: &str) -> bool {
        if self.seen.is_empty() { self.items.iter().any(|(n, _)| n == name) } else { self.seen.contains(name) }
    }

    /// Add NAME, not there yet.
    fn push(&mut self, name: String, value: String) {
        if !self.seen.is_empty() {
            self.seen.insert(name.clone());
        } else if self.items.len() >= 8 {
            self.seen = self.items.iter().map(|(n, _)| n).chain([&name]).cloned().collect();
        }
        self.items.push((name, value));
    }
}
