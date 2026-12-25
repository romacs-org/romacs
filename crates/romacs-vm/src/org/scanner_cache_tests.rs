#![forbid(unsafe_code)]

use super::{Config, FaceKind, fontify_runs};

/// An item is coloured after its whole list was read, so an opening line
/// without an end must not hide the ends above it.
#[test]
fn unclosed_line_leaves_what_is_above_it_its_colours() {
    let shapes = [(":drw:", ":end:"), ("#+begin_example", "#+end_example"), ("#+begin: d", "#+end:")];
    for (open, close) in shapes {
        let closed = format!("- x\n  {open}\n  y\n  {close}\n");
        let doc = format!("{closed}  {open}\n  w\n");
        let colours = |doc: &str| -> Vec<(usize, usize, FaceKind)> {
            let runs = fontify_runs(doc.as_bytes(), 0, 0..doc.len(), &Config::default()).runs;
            runs.iter().filter(|run| run.end <= closed.len()).map(|run| (run.start, run.end, run.face)).collect()
        };
        assert!(!colours(&closed).is_empty(), "{open}");
        assert_eq!(colours(&doc), colours(&closed), "{open}");
    }
}
