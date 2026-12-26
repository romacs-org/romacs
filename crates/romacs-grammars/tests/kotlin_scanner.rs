//! Kotlin's scanner returns at the end of any text, where upstream's never did
//! if only an annotation came last, and reads a text once.
use std::sync::mpsc;
use std::time::Duration;

/// The most memory this process may map, in bytes: macOS has no such limit.
#[cfg(target_os = "linux")]
const MEMORY: u64 = 2 << 30;

fn kotlin() -> tree_sitter::Parser {
    let kotlin = romacs_grammars::BUNDLED
        .iter()
        .find(|grammar| grammar.name == "kotlin")
        .expect("Kotlin");
    let mut parser = tree_sitter::Parser::new();
    parser
        .set_language(&kotlin.language.into())
        .expect("its ABI");
    parser
}

/// The kind of the root TEXT parses to, unless the parse never ends.
fn root(text: &'static str) -> Option<String> {
    let (sender, receiver) = mpsc::channel();
    // A thread the scanner keeps ends with the process.
    std::thread::spawn(move || {
        let mut parser = kotlin();
        let _ = sender.send(
            parser
                .parse(text, None)
                .map(|tree| tree.root_node().kind().to_owned()),
        );
    });
    receiver
        .recv_timeout(Duration::from_secs(20))
        .ok()
        .flatten()
}

/// The last text of each loop of the scanner that runs over text: where a
/// constructor, or a getter or setter, could follow an annotation, and
/// everything else it skips.
#[test]
fn a_text_can_end_inside_anything_the_scanner_skips() {
    #[cfg(target_os = "linux")]
    {
        use rustix::process::{Resource, Rlimit, getrlimit, setrlimit};
        let limit = Rlimit {
            current: Some(MEMORY),
            maximum: getrlimit(Resource::As).maximum,
        };
        setrlimit(Resource::As, limit).expect("a memory limit");
    }
    for text in [
        "class A\n@Foo",
        "class A {\n  val a = 1\n  @Foo",
        "class A {\n  val a = 1\n  @Foo(",
        "val a = \"\"\"b",
        "val a = 1\n/* b /* c",
        "class A {\n  var a = 1\n  set(",
        "val a = 1\npublic private ",
        "class A\nconstructor ",
        "val a = 1\nelse ",
        "val a = b ",
        "val a = b? ",
    ] {
        assert_eq!(root(text).as_deref(), Some("source_file"), "{text:?}");
    }
}

/// The bytes the parser asks for to parse LINES lines that each have two
/// readings.  The tree has no error, but one of the readings meets one.
fn bytes_read(lines: usize) -> usize {
    let text = "    if (a < 5) b(c.size + a)\n".repeat(lines);
    let text = format!("fun f() {{\n{text}}}\n");
    let mut parser = kotlin();
    let mut read = 0;
    let tree = parser.parse_with_options(
        &mut |byte, _| {
            let rest = &text.as_bytes()[byte.min(text.len())..];
            let chunk = &rest[..rest.len().min(256)];
            read += chunk.len();
            chunk
        },
        None,
        None,
    );
    assert!(!tree.expect("a tree").root_node().has_error());
    read
}

/// Upstream's scanner takes the rest of the text for a string's wherever the
/// parser recovers from an error, so its time grew with the square of the
/// text.
#[test]
fn a_reading_with_an_error_does_not_scan_the_rest_of_the_text() {
    let tree = kotlin()
        .parse("val a = \"\"\"b $c d\"\"\"\n", None)
        .expect("a tree");
    let sexp = tree.root_node().to_sexp();
    assert_eq!(
        sexp.matches("string_content").count(),
        2,
        "an open string has its content: {sexp}"
    );
    let (short, long) = (bytes_read(200), bytes_read(800));
    assert!(long < 5 * short, "{short} bytes read, then {long}");
}
