//! Kotlin's scanner returns at the end of any text: upstream's never did
//! where only an annotation came last, and nothing can end such a call.
use std::sync::mpsc;
use std::time::Duration;

/// The most memory this process may map, in bytes: macOS has no such limit.
#[cfg(target_os = "linux")]
const MEMORY: u64 = 2 << 30;

/// The kind of the root TEXT parses to, unless the parse never ends.
fn root(text: &'static str) -> Option<String> {
    let kotlin = romacs_grammars::BUNDLED
        .iter()
        .find(|grammar| grammar.name == "kotlin")
        .expect("Kotlin");
    let (sender, receiver) = mpsc::channel();
    // A thread the scanner keeps ends with the process.
    std::thread::spawn(move || {
        let mut parser = tree_sitter::Parser::new();
        parser
            .set_language(&kotlin.language.into())
            .expect("its ABI");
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
