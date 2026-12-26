//! The bound against a grammar that parses `endless` for ever, upstream's of
//! Kotlin, whose scanner ours corrects, and against the shipped ones.
use super::native::{Chunk, Language, Parser, Source, Tree};
use super::bound::Halt;
use std::cell::Cell;
use std::sync::{Arc, Weak};

/// A text read in runs of 4 KB, counting them.
struct Text {
    text: String,
    // CELL(Plain)
    reads: Cell<usize>,
}
impl Source for Text {
    fn read(&self, offset: usize) -> Chunk<'_> {
        self.reads.set(self.reads.get() + 1);
        let bytes = self.text.as_bytes().get(offset..).unwrap_or_default();
        Chunk::Text(&bytes[..bytes.len().min(4096)])
    }
    fn len(&self) -> usize {
        self.text.len()
    }
}

/// How TEXT's parse in the grammar NAME ends, and the reads it took.
fn parse(name: &str, text: String, wanted: &Weak<()>) -> (Result<bool, Halt>, usize) {
    let (end, reads) = tree(name, text, wanted);
    (end.map(|tree| tree.is_some()), reads)
}
/// The end of that parse itself.
fn tree(name: &str, text: String, wanted: &Weak<()>) -> (Result<Option<Tree>, Halt>, usize) {
    let grammar = match name {
        "kotlin" => tree_sitter_kotlin_ng::LANGUAGE,
        _ => romacs_grammars::BUNDLED.iter().find(|grammar| grammar.name == name).expect("a bundled grammar").language,
    };
    let mut parser = Parser::new();
    assert!(parser.set_language(&Language::from_function(grammar)));
    let text = Text { text, reads: Cell::new(0) };
    let end = parser.parse(None, &text, wanted);
    (end, text.reads.get())
}

/// A VM with upstream's Kotlin grammar.
pub(super) fn kotlin_vm() -> crate::Vm {
    crate::register_bundled_grammars(vec![crate::BundledGrammar {
        name: "kotlin", language: tree_sitter_kotlin_ng::LANGUAGE, url: "", commit: "",
    }]);
    let mut vm = crate::Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm
}

fn endless() -> String {
    format!("\"\"{{e\nr\n#ofte,\n{}", "    val a = b(c)\n".repeat(20))
}

/// Alone, or before a text its scanner reads to the end at every step.
#[test]
fn an_endless_parse_is_refused_whatever_follows_it() {
    let wanted = Arc::new(());
    let (alone, _) = parse("kotlin", endless(), &Arc::downgrade(&wanted));
    assert!(matches!(alone, Err(Halt::Refused(_))), "{alone:?}");
    let (before, reads) = parse("kotlin", endless() + &"fun f(a: Int): Int {\n    return a + 1\n}\n".repeat(2500), &Arc::downgrade(&wanted));
    assert!(matches!(before, Err(Halt::Refused(_))), "{before:?}");
    assert!(reads < 40_000, "read its text over and over: {reads} reads");
}

/// Balancing a dense tree stands at its last byte far longer than a parse
/// may; a parse nobody waits for any more stops.
#[test]
fn a_long_honest_parse_ends_by_itself_or_when_unwanted() {
    let dense = || format!("[{}1]", "1,".repeat(60_000));
    let wanted = Arc::new(());
    let asked = Arc::downgrade(&wanted);
    assert_eq!(parse("json", dense(), &asked).0, Ok(true));
    drop(wanted);
    assert_eq!(parse("json", dense(), &asked).0, Err(Halt::Stopped));
}

/// A key in a large text replaces its tree: freeing the old one, node by
/// node, is not the evaluator's. A small one is, sooner than handed over.
#[test]
fn a_large_tree_is_freed_on_another_thread() {
    let wanted = Arc::new(());
    let freed = |digits: usize| {
        let (tree, _) = tree("json", format!("[{}1]", "1,".repeat(digits)), &Arc::downgrade(&wanted));
        let held = super::memory::held();
        drop(tree.unwrap().unwrap());
        held - super::memory::held()
    };
    assert!(freed(100) > 0, "a small tree is not freed here");
    assert_eq!(freed(60_000), 0, "a large tree is freed here");
}

/// A window at the end of a megabyte whose last part is endless, as after
/// `end-of-buffer`, while the thread still reads what comes before: every
/// frame that lays it out, for a scroll or a property, asks for a view of
/// its rows. They are parsed once until an edit, not a second a frame. No
/// frame is drawn here and no parse has a thread: nothing but what the text
/// remembers keeps the next one from them.
#[test]
fn a_view_given_up_is_not_tried_again() {
    let mut vm = kotlin_vm();
    vm.eval_source(&format!("(progn (insert {:?}) (treesit-parser-create 'kotlin))", endless())).unwrap();
    let tries = |vm: &mut crate::Vm, start, end| {
        let buffer = vm.eval_source_raw("(current-buffer)").unwrap();
        let before = super::native::parses_on_this_thread();
        assert!(vm.treesit_view_begin(buffer, start, end).unwrap().is_none(), "the view has no tree");
        super::native::parses_on_this_thread() - before
    };
    assert_eq!(tries(&mut vm, 0, 60), 1);
    assert_eq!(tries(&mut vm, 0, 60), 0, "the same rows");
    assert_eq!(tries(&mut vm, 30, 90), 0, "scrolled");
    vm.eval_source("(insert \" \")").unwrap();
    assert_eq!(tries(&mut vm, 0, 60), 1, "edited");
}
