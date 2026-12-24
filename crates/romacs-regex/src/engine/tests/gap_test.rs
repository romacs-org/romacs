//! However a search or a compilation spends its time, it looks for `C-g`
//! after so much work, counted at each loop (`gap`), not timed.
use super::bound_tests::{FAMILIES, Random, texts};
use crate::EmacsStr;
use crate::engine::gap;
use crate::engine::pattern::{CompiledPattern, regex_compile_lisp_with_translation};
use crate::engine::search::{STARTS, Search, Window};
use crate::engine::facts::{Run, Tables};
use crate::standard::Standard;
use crate::syntax_class::SyntaxClass;
use crate::engine::translate::CaseTranslation;
use crate::test_utils::{Rng, find, lab, match_at};

fn compile(source: &str, fold: bool) -> Result<CompiledPattern, String> {
    regex_compile_lisp_with_translation(&EmacsStr::new(source.as_bytes(), true), false, fold.then(CaseTranslation::standard), &gap::look).map_err(|error| format!("{error:?}"))
}

/// The longest gap of a search each way over TEXT, or a part of it, until
/// its deadline.
fn searched(pattern: &CompiledPattern, text: &str, more: bool, allowance: Option<u64>) -> usize {
    let size = text.len().cast_signed();
    let each = |(start, range)| gap::longest(300, || {
        drop(lab(|lab| (lab.quit, lab.allowance) = (gap::look, allowance), || {
            find(pattern, text.as_bytes(), start, range, &Standard, 0, more)
        }));
    });
    each((0, size)).max(each((text.len(), -size)))
}

/// SOURCE's gaps over TEXTS, however failures are recorded.
fn gaps(source: &str, texts: &[String]) -> Vec<(usize, String)> {
    let mut found = Vec::new();
    for fold in [false, true] {
        let pattern = compile(source, fold).expect("compiles");
        for (shape, text) in texts.iter().enumerate() {
            for mode in [None, Some(0)] {
                let gap = searched(&pattern, text, shape % 2 == 0, mode);
                found.push((gap, format!("{} text {shape} fold {fold} {mode:?}", head(source))));
            }
        }
    }
    found
}

fn head(source: &str) -> String {
    source.chars().take(120).collect()
}

fn assert_under(limit: usize, mut found: Vec<(usize, String)>) {
    found.sort_unstable();
    let worst: Vec<_> = found.iter().rev().take(8).map(|(gap, what)| format!("{gap} {what}")).collect();
    println!("{limit}:\n{}", worst.join("\n"));
    assert!(found.last().is_some_and(|worst| worst.0 <= limit), "over {limit}:\n{}", worst.join("\n"));
}

#[test]
fn searches_look_after_a_few_thousand_steps() {
    let mut random = Random(20_261_223);
    let random = (0..40).map(|_| random.pattern(2) + ";;");
    let texts = texts(16_384);
    assert_under(32_768, FAMILIES.iter().map(|&source| source.to_owned()).chain(random).flat_map(|source| gaps(&source, &texts)).collect());
}

/// Long stacks, wide unions, long literals, groups and minimums, and for
/// lockstep many loops around many paths, and paths far into literals.
#[test]
fn searches_under_stress_look_as_often() {
    let arms = |n: u8| (0..n).map(|i| format!(r"[{}é]", char::from(b'a' + i))).collect::<Vec<_>>().join(r"\|");
    let pairs = (0..60).map(|i| format!("a{}", char::from(b'b' + i % 24))).collect::<Vec<_>>().join(r"\|");
    let sources = [
        format!(r"\(?:{}\(?:{pairs}\|.\)*{}\)\{{2\}};", r"\(?:".repeat(60), r"b?\)*".repeat(60)),
        format!(r"\(?:a\|a\)*{}[;c]", "a".repeat(40_000)),
        format!(r"\(?:a\|a\)*\(?:a\|a\)*q\|\(?:{}\)\|{}[;q]", (1..11).map(|n| format!(r"\(?{n}:{}\)", "a".repeat(1400))).collect::<Vec<_>>().join(r"\|"), r"\(z\)".repeat(120)),
        format!(r"\(?:{}\)*;;", arms(32)),
        format!(r"\(?:{}\)*;;", (0..32).map(|i| format!(r"[^{}é]", char::from(b'a' + i % 26))).collect::<Vec<_>>().join(r"\|")),
        r"\(?:\(?:\(?:\|a\)\{50000\}\)\{18\}\(?:\|\)\{20\}\)*b".to_owned(),
        r"\(?:\(?:\|a\)\{60000\}\(?:\|\)\{20\}\)*b".to_owned(),
        r"\(?:\(a*?\)\{3,9\}\(?:\|b\)\{2,30\}\)*?;;".to_owned(),
        format!(r"\(?:{}\)*;;", arms(26)),
        format!(r"\(?:{}\)*;;", arms(26).replace(']', r"]?")),
        "a".repeat(40_000) + "b",
        format!(r"\(?:{}\)*b", "a".repeat(5000)),
        r"\(a*\)\1b".to_owned(),
        r"a\{60000\}b".to_owned(),
        r"\(?:a\{30000\}\)*?b".to_owned(),
    ];
    let texts = ["a".repeat(150_000), "aA".repeat(75_000), "ü".repeat(75_000)];
    assert_under(32_768, sources.iter().flat_map(|source| gaps(source, &texts)).collect());
}

/// What a failure undoes is work, and what a look back passes over between
/// two paths, right after a filter has passed its stretch too.
#[test]
fn long_ways_back_are_looked_from() {
    let groups = format!(r"xy\|\(?:{}\(?:a\|ac\)\)+z", r"\(\)".repeat(255));
    let undone = searched(&compile(&groups, false).expect("compiles"), &("x".repeat(200_000) + &"a".repeat(700)), false, None);
    let sparse = compile(r"\(?:[a-f]\|[a-f]\)*\(?:[a-f]\|[a-f]\)*[;,]", false).expect("compiles");
    let text = "x".repeat(4_000_000) + &"a".repeat(2_500_000);
    let passed = gap::longest(0, || drop(lab(|lab| lab.quit = gap::look, || {
        find(&sparse, text.as_bytes(), text.len(), -text.len().cast_signed(), &Standard, 0, false)
    })));
    assert!(undone <= 32_768 && passed <= 32_768, "{undone} undone, {passed} passed");
}

/// So is one frame's undoing longer than a look may wait for.
#[test]
fn undoing_one_choice_is_looked_from() {
    let body = r"\(b\)\(c\)\(d\)\(e\)".repeat(8);
    let pattern = compile(&format!(r"\(?:{body}\)\{{2000\}}x\|bz"), false).expect("compiles");
    let text = "bcde".repeat(16_000) + "y";
    let gap = gap::longest(300, || {
        assert_eq!(lab(|lab| (lab.quit, lab.allowance) = (gap::look, Some(u64::MAX)), || match_at(&pattern, text.as_bytes(), 0, text.len(), &Standard, 0, false)).0, Ok(None));
    });
    assert!(gap <= 32_768, "{gap}");
}

/// Searches whose filters find no start look together, long ones or short.
#[test]
fn searches_without_a_start_look_together() {
    // One byte, a set, a literal and a class.
    for source in ["b", "[b-z]", "bcd", r"\s-b"] {
        let pattern = compile(source, false).expect("compiles");
        for size in [100, 100_000] {
            let text = "a".repeat(size);
            let looks = std::cell::Cell::new(0);
            for _ in 0..4_000_000 / size {
                let window = Window { text: text.as_bytes(), stop: size, more: false, base: 0, facts: None, mark: 0, quit: &|| { looks.set(looks.get() + 1); false } };
                assert_eq!(Search::default().find(&pattern, window, 0, size), Ok(None));
            }
            assert!(looks.get() >= 5, "{source} in {size} bytes: {} looks", looks.get());
        }
    }
}

/// Bytes a filter passes over are cheap, and it looks once in a stretch.
#[test]
fn filters_look_once_in_a_stretch() {
    let texts = texts(1 << 20);
    let sources = [r"\s-+?ab;;", "é;;", r"\(?:foo\|bar\);", r"[0-9]+;;", r"\sw\s-\s-;;"];
    assert_under(STARTS + 32_768, sources.iter().flat_map(|source| gaps(source, &texts)).collect());
}

/// What a filter asks the caller of a character with a property is no cheap
/// byte: here each answer counts, over stretches of one character or long
/// ones, with a letter's other case asked for too.
#[test]
fn filters_look_as_often_where_tables_vary() {
    struct Varied { stretch: usize, tables: u64 }
    impl Tables for Varied {
        fn class(&self, _: u64, code: u32) -> SyntaxClass { gap::step(1); Standard.class(0, code) }
        fn member(&self, set: u8, code: u32) -> bool { Standard.member(set, code) }
        fn varies(&self) -> bool { true }
        fn run(&self, at: usize) -> Run {
            gap::step(1);
            let nth = at / self.stretch;
            Run { table: (nth as u64 + 1) % self.tables, start: nth * self.stretch, end: (nth + 1) * self.stretch }
        }
    }
    let text = "ak;".repeat(100_000);
    let size = text.len().cast_signed();
    for source in [r"\s-b", "[[:space:]]b"] {
        let pattern = compile(source, true).expect("compiles");
        for (stretch, tables) in [(1, 1), (1, 3), (2, 3), (text.len(), 3)] {
            let each = |(start, range)| {
                let gap = gap::longest(0, || drop(lab(|lab| lab.quit = gap::look, || find(&pattern, text.as_bytes(), start, range, &Varied { stretch, tables }, 0, false))));
                assert!(gap <= 32_768, "{gap}: {source} from {start}, {stretch} at a time, of {tables}");
            };
            each((0, size));
            each((text.len(), -size));
        }
    }
}

/// Searches too short to look themselves look together, whatever part of a
/// quantum each takes (`test_utils`).
#[test]
fn searches_in_a_row_look_as_one_does() {
    let mut random = Random(20_261_225);
    let random: Vec<_> = (0..20).map(|_| random.pattern(2) + ";").collect();
    let mut length = Rng(20_261_224);
    for source in FAMILIES.iter().copied().chain(random.iter().map(String::as_str)) {
        let pattern = compile(source, false).expect("compiles");
        for _ in 0..3 {
            let size = 1 + length.below(4096);
            let text = &texts(size)[length.below(4)];
            for _ in 0..24 {
                assert!(match_at(&pattern, text.as_bytes(), 0, text.len(), &Standard, 0, false).is_ok(), "{source}");
            }
        }
    }
}

/// So it does over many windows, though it finds no start in any.
#[test]
fn a_search_over_many_windows_looks() {
    let text = "a".repeat(4096);
    let pattern = compile(r"\s-b", false).expect("compiles");
    let window = |text| Window { text, stop: 4096, more: true, base: 0, facts: None, mark: 0, quit: &gap::look };
    let gap = gap::longest(0, || {
        let mut search = Search::default();
        for _ in 0..1000 { assert_eq!(search.find(&pattern, window(text.as_bytes()), 0, 4096), Ok(None)); }
    });
    assert!(gap <= STARTS + 4096, "{gap}");
}

/// The passes over a whole program look between them only, and a program's
/// size is limited.
#[test]
fn a_compilation_looks_after_a_bounded_stretch() {
    let ranges: String = (0..60_000u32).filter_map(|i| char::from_u32(0x1_0000 + 2 * i)).collect();
    let nested = |n: usize| r"\(?:".repeat(n) + "a" + &r"\)*".repeat(n);
    let sources = [
        "a".repeat(1 << 20), "a*".repeat(20_000), "ab?".repeat(10_000), r"a\|".repeat(10_000) + "b", r"\(a\)".repeat(8000),
        "*".repeat(1 << 18), format!("a{}", "*".repeat(1 << 18)), format!("a{}", r"\{0\}".repeat(50_000)),
        nested(5000), nested(20_000), format!("[{ranges}]"), format!("[{ranges}]").repeat(4),
        "[[:alpha:]".repeat(20_000), "[a".repeat(200_000), r"\(".repeat(200_000), r"[a-\U0010FFFF]".to_owned(),
        "[\u{0}-\u{10FFFF}]".repeat(200), "\n".repeat(200_000) + "^", r"\`".repeat(20_000) + "^a",
        r"\(?:a*b\)\{2,9\}".repeat(500),
    ];
    let found = sources.iter().flat_map(|source| [false, true].map(|fold| {
        (gap::longest(0, || drop(compile(source, fold))), format!("{} fold {fold}", head(source)))
    }));
    assert_under(1 << 21, found.collect());
}
