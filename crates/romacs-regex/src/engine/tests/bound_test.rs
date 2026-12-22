//! A search's work is bounded by its pattern times its text, counted (not
//! timed) through the entries the host calls, in both directions.
use crate::engine::pattern::regex_compile;
use crate::engine::run::{PEAK_STORAGE, Recording};
use crate::engine::search::{HorizonSearch, re_search, re_search_horizon};
use crate::engine::syntax::DefaultSyntaxLookup;
use crate::test_utils::recording;
use crate::{matcher_work, take_matcher_error};

/// Five doublings from FIRST.
fn sizes(first: usize) -> [usize; 6] {
    std::array::from_fn(|k| first << k)
}

/// Failing or late-matching searches over long runs.
const FAMILIES: &[&str] = &[
    // Adjacent stars, plain, over classes, `.` and syntax.
    r"a*a*a*b", r"a+a+a+b", r"[a-z]*[a-y]*[a-x]*[0-9]", r".*.*.*;", r"\w*\w*\w*;", r"\w+\s-*\w+\s-*(",
    r"[^;]*[^:]*[^,]*;", r"x?a*y?a*z?a*;", r"\(a*\)\(a*\)\(a*\);",
    // Lazy stars.
    r"a*?a*?a*?;", r".*?.*?.*?;", r"\(?:a*?\)*?;", r"[a-z]*?[a-z]*;", r"a+?a+?;",
    // Nested and nullable loops.
    r"\(a*\)*;", r"\(a+\)+;", r"\(\(a*\)*\|b\)*c", r"\(?:\(?:a?\)*\(?:a?\)*\(?:a?\)*\(?:a?\)*\)*;",
    r"\(\(a*\)+\(b*\)+\)+;", r"\(?:a*b*\)*\(?:b*a*\)*;",
    // Alternations in a loop.
    r"\(?:a\|a\)*;", r"\(?:a\|aa\|aaa\)*;", r"\(?:.\|\n\)*;", r"\(?:[^;]\|a\)*;", r"\(a\|\(a\)\|[a-z]\)*;",
    r#"\([^\n=;{}/'"]\|'\([^\n']\|\\.\)*'\|"\([^\n"]\|\\.\)*"\)*;"#,
    // Counted loops.
    r"a\{2,50\}a\{2,50\};", r"\(?:a\{1,3\}\)*;", r"\(?:a*b?\)\{3,9\};", r"\(?:a\|aa\)\{2,40\};",
    r"\(?:\(?:a?\)\{0,4\}\)\{2,6\};", r"a*a\{20\};",
    // Assertions between loops.
    r"\_<a*\_>a*;", r"\ba*\Ba*;", r"^a*a*$;", r"\(?:^\|a\)*;",
];

/// Runs, mixtures and short lines, none with a `;` but for the last byte.
fn texts(size: usize) -> [String; 4] {
    let of = |unit: &str| format!("{}!;", unit.repeat(size / unit.len()));
    [of("a"), of("ab"), of("aab a\n"), of("aaaa'aé\"b")]
}

fn work(pattern: &str, text: &str, forward: bool, mode: Recording) -> (u64, bool) {
    let compiled = regex_compile(pattern, false, false).expect("pattern compiles");
    let size = text.len().cast_signed();
    let (start, range) = if forward { (0, size) } else { (text.len(), -size) };
    let before = matcher_work();
    let _ = recording(mode, || re_search(&compiled, text.as_bytes(), start, range, &DefaultSyntaxLookup, 0));
    (matcher_work() - before, take_matcher_error().is_some())
}

/// Report each doubling that costs more than 2.5 times as much. Under 32
/// units a byte a search has not left its ordinary phase, or just has.
fn superlinear(pattern: &str, first: usize) -> Vec<String> {
    let sizes = sizes(first);
    let mut found = Vec::new();
    for shape in 0..4 {
        for forward in [true, false] {
            let costs: Vec<_> = sizes.iter().map(|&n| work(pattern, &texts(n)[shape], forward, Recording::WHEN_BUSY)).collect();
            let grows = costs.windows(2).zip(&sizes[1..]).any(|(pair, &n)| {
                pair[1].0 > 32 * n as u64 && pair[1].0 * 2 > pair[0].0 * 5
            });
            // A sum over all doublings catches slow growth in each.
            let overall = costs[5].0 > 32 * sizes[5] as u64 && costs[5].0 > 40 * costs[1].0.max(32 * sizes[1] as u64);
            if grows || overall { found.push(format!("{pattern} text {shape} forward {forward}: {costs:?}")); }
        }
    }
    found
}

#[test]
fn work_is_linear_in_the_text() {
    let found: Vec<_> = FAMILIES.iter().flat_map(|pattern| superlinear(pattern, 1024)).collect();
    assert!(found.is_empty(), "{}", found.join("\n"));
}

/// A generator of nested loops, alternations and counts over a few atoms.
struct Random(u64);

impl Random {
    fn below(&mut self, n: usize) -> usize {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        usize::try_from(self.0 >> 33).expect("31 bits") % n
    }

    fn pick(&mut self, of: &[&'static str]) -> &'static str {
        of[self.below(of.len())]
    }

    fn pattern(&mut self, depth: usize) -> String {
        let mut out = String::new();
        for _ in 0..=self.below(3) {
            if depth > 0 && self.below(5) < 2 {
                let open = self.pick(&[r"\(", r"\(?:"]);
                let arms: Vec<_> = (0..=self.below(3)).map(|_| self.pattern(depth - 1)).collect();
                for part in [open, &arms.join(r"\|"), r"\)"] { out += part; }
            } else {
                out += self.pick(&["a", "b", "ab", ".", "[ab]", "[^b;]", r"\w", r"\s-", r"\(?:\)", "é", r"\Sw"]);
            }
            out += self.pick(&["", "", "*", "*", "+", "?", "*?", "+?", "??", r"\{0,3\}", r"\{2,5\}", r"\{2,\}"]);
        }
        out
    }
}

#[test]
fn work_of_random_patterns_is_linear_in_the_text() {
    let mut random = Random(20_261_222);
    let found: Vec<_> = (0..16).flat_map(|_| superlinear(&(random.pattern(2) + ";;"), 512)).collect();
    assert!(found.is_empty(), "{} of them\n{}", found.len(), found.join("\n"));
}

/// With one block of record the work is quadratic again: the ceiling ends it.
#[test]
fn the_ceiling_stops_a_search_whose_record_is_too_small() {
    for forward in [true, false] {
        let costs: Vec<_> = [32_768, 65_536].iter()
            .map(|&n| work(r"\(?:a\|a\)*\(?:a\|a\)*;", &"a".repeat(n), forward, Recording::TINY))
            .collect();
        assert!(costs.iter().all(|cost| cost.1), "no error: {costs:?}");
        assert!(costs[1].0 < costs[0].0 * 5 / 2, "{costs:?}");
    }
}

/// A search over a tentative end does no more than one over the whole text.
#[test]
fn a_tentative_end_stops_at_the_first_candidate_that_reaches_it() {
    let compiled = regex_compile("a*a*a*;", false, false).expect("pattern compiles");
    let text = "a".repeat(131_072);
    let before = matcher_work();
    let found = re_search_horizon(&compiled, text.as_bytes(), 0, 131_072, &DefaultSyntaxLookup, 0, true);
    assert_eq!(found, HorizonSearch::HitHorizon(0));
    assert!(matcher_work() - before < 4 * 131_072);
}

/// Whatever the pattern and however long the text, a search holds at most
/// two full stacks and the record.
#[test]
fn memory_is_under_a_fixed_limit() {
    const LIMIT: usize = 57 << 20;
    let patterns = [
        r"a*a*a*b", r"\(\(a*\)*\|b\)*c", r"\(a\|\(a\)\|[a-z]\)*;", r"\(?:^\|a\)*;", r"\(?:a*b?\)\{3,9\};",
        r"\(\(a\|b\|ab\)\)*\2c",
    ];
    let mut full = 0;
    for pattern in patterns {
        for text in ["a".repeat(1_100_000), "ab".repeat(550_000)] {
            PEAK_STORAGE.set(0);
            let (_, gave_up) = work(pattern, &text, true, Recording::WHEN_BUSY);
            let peak = PEAK_STORAGE.get();
            assert!(peak <= LIMIT, "{pattern}: {peak} bytes");
            full += usize::from(gave_up && peak > LIMIT / 2);
        }
    }
    assert!(full > 0, "no search filled its stacks");
}

/// So does a pattern with millions of states, which get no more room in the
/// record than a block of a megabyte.
#[test]
fn a_program_of_many_states_keeps_to_the_limit() {
    let wide = format!(r"\(?:a*\)*z\(?:{}\)\{{4095\}}", "b?".repeat(2048));
    PEAK_STORAGE.set(0);
    let (_, gave_up) = work(&wide, &"a".repeat(1000), true, Recording::ALWAYS);
    let peak = PEAK_STORAGE.get();
    assert!(!gave_up && (1 << 20..=17 << 20).contains(&peak), "{peak} bytes");
}

/// A back reference cannot use the record: its work limit ends it, and the
/// error says so.
#[test]
fn a_back_reference_gives_up_and_says_why() {
    let compiled = regex_compile(r"\(a*\)*\1b", false, false).expect("pattern compiles");
    let text = "a".repeat(3000);
    let before = matcher_work();
    assert_eq!(re_search(&compiled, text.as_bytes(), 0, 3000, &DefaultSyntaxLookup, 0), None);
    assert!(matcher_work() - before < 1 << 29);
    assert!(take_matcher_error().is_some_and(|why| why.contains("back reference")));
    assert_eq!(take_matcher_error(), None, "asking forgets it");
}

/// More of the above: `SEED=N cargo test ... -- --ignored many_random`.
#[test]
#[ignore = "a survey, minutes long"]
fn many_random_patterns() {
    let seed = std::env::var("SEED").ok().and_then(|seed| seed.parse().ok()).unwrap_or(1);
    let mut random = Random(seed);
    for _ in 0..80 {
        let pattern = random.pattern(3) + ";;";
        for line in superlinear(&pattern, 512) { println!("BAD {line}"); }
        let most = (0..4).flat_map(|shape| [true, false].map(|forward| work(&pattern, &texts(16_384)[shape], forward, Recording::WHEN_BUSY))).max();
        // The last doubling, of the searches that left the ordinary phase.
        let ratio = (0..4).flat_map(|shape| [true, false].map(|forward| {
            let [half, whole] = [8192, 16_384].map(|n| work(&pattern, &texts(n)[shape], forward, Recording::WHEN_BUSY).0);
            if half > 32 * 8192 { whole * 100 / half } else { 0 }
        })).max().unwrap_or(0);
        println!("COST {} {ratio} {} {pattern}", most.map_or(0, |(work, _)| work / 16_384), most.is_some_and(|(_, error)| error));
    }
}
