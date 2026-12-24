//! A pattern whose every alternative begins with `^` searches line starts
//! only, and one that begins with `` \` `` the start of the text.

use crate::engine::pattern::{MatchRegisters, regex_compile};
use crate::engine::search::starts::StartAnchor;
use crate::engine::syntax::DefaultSyntaxLookup;
use crate::test_utils::{attempts, every_start, re_search};

fn anchor_of(pattern: &str) -> StartAnchor {
    regex_compile(pattern, false, false).expect("pattern compiles").program.anchor
}

#[test]
fn start_anchor_sees_through_alternations_groups_and_jumps() {
    for (pattern, expected) in [
        ("^a", StartAnchor::Line),
        ("\\(?:^a\\|^b\\)c", StartAnchor::Line),
        ("\\(^a\\|^b\\)", StartAnchor::Line),
        (
            "\\(?:^[ \t]*[-+]\\|^[ \t]+[*]\\)[ \t]+\\(.*?[ \t]+::\\)",
            StartAnchor::Line,
        ),
        ("\\(?:\\(?:^a\\)\\|\\(^b\\|^c\\)\\)", StartAnchor::Line),
        ("\\(?:\\`a\\|^b\\)", StartAnchor::Line),
        ("\\(?:^a?\\)+b", StartAnchor::Line),
        ("\\`a\\|\\`b", StartAnchor::Text),
        ("\\(?:\\`a\\|\\(\\`b\\)\\)", StartAnchor::Text),
        // Some path consumes, succeeds or tests something else first.
        ("\\(?:^a\\|b\\)", StartAnchor::None),
        ("\\(?:^a\\)?b", StartAnchor::None),
        ("\\(?:^a\\)*b", StartAnchor::None),
        ("\\(?:^a\\)*?b", StartAnchor::None),
        ("\\(?:^\\|x\\)", StartAnchor::None),
        ("\\(?:^a\\|\\)", StartAnchor::None),
        ("\\(?:^a\\|$\\)", StartAnchor::None),
        ("\\(?:^a\\|\\=b\\)", StartAnchor::None),
        ("\\(?:^a\\|\\bb\\)", StartAnchor::None),
        ("a^", StartAnchor::None),
        ("", StartAnchor::None),
    ] {
        assert_eq!(anchor_of(pattern), expected, "{pattern:?}");
    }
}

/// A search tries only line starts, in either direction.
#[test]
fn an_anchored_search_tries_line_starts_only() {
    let text = b"  - item\n  plain line\n * star\n- first\n+ plus\n  + deep, y, q and z\n";
    let size = text.len().cast_signed();
    let line_starts = 1 + memchr::memchr_iter(b'\n', text).count() as u64;
    for pattern in ["^zzz", "\\(?:^ +\\*\\|^-\\) \\(q+\\)", "\\(^zzz\\|^yyy\\)"] {
        let compiled = regex_compile(pattern, false, false).expect("pattern compiles");
        for (start, range) in [(0, size), (text.len(), -size)] {
            let (found, tried) = attempts(|| re_search(&compiled, text, start, range, &DefaultSyntaxLookup, 0));
            assert_eq!(found, None);
            assert_eq!(tried, line_starts, "{pattern:?} from {start}");
        }
    }
    let compiled = regex_compile("\\`zzz", false, false).expect("pattern compiles");
    for (start, range, tries) in [(0, size, 1), (1, size - 1, 0), (text.len(), -size, 1), (text.len(), 1 - size, 0)] {
        let (_, tried) = attempts(|| re_search(&compiled, text, start, range, &DefaultSyntaxLookup, 0));
        assert_eq!(tried, tries, "from {start} over {range}");
    }
}

/// Random `\(?:^A\|^B\)C` shapes over texts with newlines: the search
/// equals the exhaustive oracle, forward and backward, at every start.
#[test]
fn alternation_anchor_fuzz_agrees_with_the_exhaustive_oracle() {
    let syntax = DefaultSyntaxLookup;
    let mut rng = crate::test_utils::Rng(0x0a17_c0de);
    let atoms = [
        "a",
        "b",
        " ",
        "[ \t]*",
        "[-+]",
        "\\w+",
        ".",
        "\\(a\\|b\\)",
        "x?",
        "",
    ];
    let mut anchored = 0;
    for _ in 0..600 {
        let arms = 1 + rng.below(3);
        let mut pattern = String::from("\\(?:");
        for arm in 0..arms {
            if arm > 0 {
                pattern.push_str("\\|");
            }
            pattern.push_str(if rng.below(8) == 0 { "\\`" } else { "^" });
            for _ in 0..rng.below(3) {
                pattern.push_str(atoms[rng.below(atoms.len())]);
            }
        }
        pattern.push_str("\\)");
        for _ in 0..rng.below(3) {
            pattern.push_str(atoms[rng.below(atoms.len())]);
        }
        let Ok(compiled) = regex_compile(&pattern, false, false) else {
            continue;
        };
        if compiled.program.anchor != StartAnchor::None {
            anchored += 1;
        }
        let text: Vec<u8> = (0..rng.below(30))
            .map(|_| b"ab \t-+\n\nx"[rng.below(9)])
            .collect();
        for start in 0..=text.len() {
            for range in [(text.len() - start).cast_signed(), -start.cast_signed()] {
                let got = re_search(&compiled, &text, start, range, &syntax, start);
                let want = every_start(|| {
                    re_search(&compiled, &text, start, range, &syntax, start)
                });
                let norm = |r: &Option<(usize, MatchRegisters)>| {
                    r.as_ref()
                        .map(|(at, regs)| (*at, regs.start.to_vec(), regs.end.to_vec()))
                };
                assert_eq!(
                    norm(&got),
                    norm(&want),
                    "{pattern:?} in {:?} from {start} range {range}",
                    String::from_utf8_lossy(&text)
                );
            }
        }
    }
    assert!(
        anchored > 300,
        "the generator must produce anchored patterns: {anchored}"
    );
}
