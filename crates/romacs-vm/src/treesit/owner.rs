//! A buffer's parsers when its text changes under them with no edit their
//! trees could follow: `set-buffer-multibyte` takes the text away from them
//! (romacs#389).

use super::{Core, Object, Parser};
use crate::{Value, Vm, data};
use std::cell::RefCell;
use std::rc::Rc;

/// What reading a unibyte buffer's text signals: VM2 parses multibyte
/// buffers only (VM2-TREESIT-RUNTIME).
pub(crate) fn needs_multibyte() -> crate::prim::Fault {
    crate::prim::Fault::Error("Tree-sitter needs a multibyte buffer".into())
}

/// The parsers of a text, as its registry holds them.
pub(crate) type Parsers = Vec<(Value, Rc<RefCell<Core>>)>;

impl Vm {
    /// Make O, BUFFER's other kind of text (`set-buffer-multibyte`, a literal
    /// file insertion), the object at INDEX: a multibyte text it replaces
    /// takes BUFFER's parsers with it (`treesit_retire`).
    pub(crate) fn treesit_replace_buffer(&mut self, index: usize, buffer: Value, o: data::Object) {
        if let data::Object::Buffer(mut text) = std::mem::replace(self.objects.entry_mut(index), o) {
            self.treesit_retire(buffer, std::mem::take(&mut text.treesit.parsers));
        }
    }
    /// The PARSERS of BUFFER's text, which BUFFER no longer has as multibyte
    /// text: BUFFER's own each deleted, as `treesit-parser-delete` leaves
    /// one, with its tree and any parse on a thread dropped and its nodes
    /// out of date. VM2 parses multibyte buffers only (VM2-TREESIT-RUNTIME).
    /// A killed indirect buffer's parser reads its own text, and keeps it.
    fn treesit_retire(&mut self, buffer: Value, parsers: Parsers) {
        for (parser, _) in parsers {
            if let Some(p) = self.treesit_parser_mut(parser).filter(|p| p.buffer == buffer) {
                *p = Parser { timestamp: p.timestamp + 1, ..p.dead() };
            }
        }
    }

    fn treesit_parser_mut(&mut self, parser: Value) -> Option<&mut Parser> {
        match self.objects.entry_mut(parser.object_index_if()?) {
            data::Object::Treesit(object) => match &mut **object {
                Object::Parser(p) => Some(p),
                _ => None,
            },
            _ => None,
        }
    }
}
