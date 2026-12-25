//! The bound against the shipped grammars: Kotlin's parses `endless` for ever.
use super::native::{Chunk, Language, Parser, Source};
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
    let grammar = romacs_grammars::BUNDLED.iter().find(|grammar| grammar.name == name).expect("a bundled grammar");
    let mut parser = Parser::new();
    assert!(parser.set_language(&Language::from_function(grammar.language)));
    let text = Text { text, reads: Cell::new(0) };
    let end = parser.parse(None, &text, wanted).map(|tree| tree.is_some());
    (end, text.reads.get())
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
