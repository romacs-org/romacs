//! Differential tests for bounded-horizon chunked search and match:
//! fixed splits (1 B, 7 B, 32 KiB) and randomized split points over GNU's
//! regex corpus and font-lock keywords must agree with whole-slice search
//! however the search finds its starts and follows its paths.
use crate::engine::facts::{Facts, Run, Tables};
use crate::engine::pattern::{CompiledPattern, MatchRegisters, regex_compile, register_position};
use crate::engine::run::Stop;
use crate::engine::search::{Search, Window};
use crate::standard::Standard;
use crate::syntax_class::SyntaxClass;
use crate::test_utils::{allowing, every_start, find, find_in, find_within, match_in, re_match, re_search};

const MARGIN: usize = 16;

fn rebase(mut r: MatchRegisters, base: usize) -> MatchRegisters {
    let base = register_position(base);
    for position in r.start.iter_mut().chain(&mut r.end) {
        if *position >= 0 { *position += base; }
    }
    r
}
fn floor_b(t: &[u8], at: usize) -> usize {
    let mut p = at.min(t.len());
    while p > 0 && p < t.len() && (t[p] & 0xC0) == 0x80 { p -= 1; }
    p
}
fn ceil_b(t: &[u8], at: usize) -> usize {
    let mut p = at.min(t.len());
    while p < t.len() && (t[p] & 0xC0) == 0x80 { p += 1; }
    p
}
fn chunk_of(bounds: &[usize], pos: usize) -> (usize, usize) {
    let i = match bounds.binary_search(&pos) { Ok(i) => i, Err(i) => i.saturating_sub(1) }.min(bounds.len() - 2);
    (bounds[i], bounds[i + 1])
}

/// Part of a text, and what holds in the whole of it.
struct Whole<'a> { text: &'a [u8], facts: &'a Facts<'a>, point: usize }

impl Whole<'_> {
    fn window(&self, (start, end): (usize, usize), stop: usize, more: bool) -> Window<'_> {
        Window { text: &self.text[start..end], stop, more, base: start, facts: Some(self.facts), mark: self.point, quit: &|| false }
    }
}

fn chunked_fwd(pat: &CompiledPattern, whole: &Whole<'_>, bounds: &[usize], origin: usize, limit: usize) -> Option<(usize, MatchRegisters)> {
    let (t, mut cur) = (whole.text, origin);
    while cur <= limit {
        if cur == limit {
            let (ws, we) = (floor_b(t, cur.saturating_sub(MARGIN)), ceil_b(t, limit + MARGIN));
            return match find_in(pat, whole.window((ws, we), cur - ws, false), cur - ws, cur - ws) {
                Ok(Some((p, r))) => Some((ws + p, rebase(r, ws))),
                _ => None,
            };
        }
        let (cs, ce) = chunk_of(bounds, cur);
        let (reach, horizon) = (ce.min(limit), ce < limit);
        let (ws, we) = if (cur == 0 || cur > cs) && (horizon || limit == t.len() || limit + MARGIN <= ce) {
            (cs, ce.min(t.len()))
        } else {
            (floor_b(t, cur.saturating_sub(MARGIN)), if horizon { reach } else { ceil_b(t, limit + MARGIN) })
        };
        match find_in(pat, whole.window((ws, we), reach - ws, horizon), cur - ws, reach - ws) {
            Ok(Some((p, r))) => return Some((ws + p, rebase(r, ws))),
            Ok(None) => if horizon { cur = reach; } else { return None; }
            Err(Stop::More(rel)) => {
                let (cand, mut span) = (ws + rel, (reach - (ws + rel)).max(16) * 2);
                let ws2 = floor_b(t, cand.saturating_sub(MARGIN));
                loop {
                    let target = (cand + span).min(limit);
                    let h = target < limit;
                    let we2 = ceil_b(t, if h { target } else { limit + MARGIN });
                    match find_in(pat, whole.window((ws2, we2), target - ws2, h), cand - ws2, target - ws2) {
                        Ok(Some((p, r))) => return Some((ws2 + p, rebase(r, ws2))),
                        Ok(None) => if h { cur = target; break; } else { return None; }
                        Err(Stop::More(r2)) if ws2 + r2 > cand => { cur = ws2 + r2; break; }
                        Err(Stop::More(_)) => { assert!(h); span = span.saturating_mul(2); }
                        Err(stop) => panic!("{stop:?}"),
                    }
                }
            }
            Err(stop) => panic!("{stop:?}"),
        }
    }
    None
}

fn chunked_bwd(pat: &CompiledPattern, whole: &Whole<'_>, bounds: &[usize], origin: usize, limit: usize) -> Option<(usize, MatchRegisters)> {
    let (t, mut cur) = (whole.text, origin);
    loop {
        let (cs, ce) = if cur == 0 { (bounds[0], bounds[1]) } else { chunk_of(bounds, cur - 1) };
        let (at_orig, lo) = (ce >= origin, cs.max(limit));
        let need_l = lo > 0 && lo == cs;
        let (ws, we, h) = if at_orig && !need_l && (origin == t.len() || origin + MARGIN <= ce) {
            (cs, ce, false)
        } else if !at_orig && !need_l && cur < ce {
            (cs, ce, true)
        } else {
            (floor_b(t, lo.saturating_sub(MARGIN)), if at_orig { ceil_b(t, origin + MARGIN) } else { ce }, !at_orig)
        };
        match find_in(pat, whole.window((ws, we), if h { we - ws } else { cur - ws }, h), cur - ws, lo - ws) {
            Ok(Some((p, r))) => return Some((ws + p, rebase(r, ws))),
            Ok(None) => { if lo <= limit { return None; } cur = floor_b(t, lo - 1).max(limit); }
            Err(Stop::More(rel)) => {
                let cand = ws + rel;
                let (ws2, we2) = (floor_b(t, cand.saturating_sub(MARGIN)), ceil_b(t, origin + MARGIN));
                if let Ok(Some((_, r))) = match_in(pat, whole.window((ws2, we2), origin - ws2, false), cand - ws2) {
                    return Some((cand, rebase(r, ws2)));
                }
                if cand <= limit { return None; }
                cur = floor_b(t, cand - 1).max(limit);
            }
            Err(stop) => panic!("{stop:?}"),
        }
    }
}

fn chunked_look(pat: &CompiledPattern, whole: &Whole<'_>, bounds: &[usize], origin: usize) -> Option<(usize, MatchRegisters)> {
    let t = whole.text;
    let (cs, ce) = if origin < t.len() { chunk_of(bounds, origin) } else { (t.len(), t.len()) };
    if origin < t.len() && (origin == 0 || origin > cs) {
        let h = ce < t.len();
        match match_in(pat, whole.window((cs, ce), ce - cs, h), origin - cs) {
            Ok(Some((e, r))) => return Some((cs + e, rebase(r, cs))),
            Ok(None) => return None,
            Err(Stop::More(_)) => {}
            Err(stop) => panic!("{stop:?}"),
        }
    }
    let (ws, mut span) = (floor_b(t, origin.saturating_sub(MARGIN)), (ce - origin).max(16) * 2);
    loop {
        let target = (origin + span).min(t.len());
        let (h, we) = (target < t.len(), ceil_b(t, target));
        match match_in(pat, whole.window((ws, we), we - ws, h), origin - ws) {
            Ok(Some((e, r))) => return Some((ws + e, rebase(r, ws))),
            Ok(None) => return None,
            Err(Stop::More(_)) => { assert!(h); span = span.saturating_mul(2); }
            Err(stop) => panic!("{stop:?}"),
        }
    }
}

fn split_bounds(t: &[u8], mut next_step: impl FnMut() -> usize) -> Vec<usize> {
    let (mut out, mut pos) = (vec![0usize], 0);
    while pos < t.len() {
        let step = next_step();
        let next = ceil_b(t, (pos + step).min(t.len()));
        pos = if next == pos { ceil_b(t, pos + 1) } else { next };
        if pos > *out.last().unwrap() { out.push(pos); }
    }
    if *out.last().unwrap() != t.len() { out.push(t.len()); }
    out
}

fn lcg(seed: &mut u64) -> usize {
    *seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
    (*seed >> 33) as usize
}

/// Every thirteenth byte and the one after it have a table of their own.
struct Striped;

impl Tables for Striped {
    fn class(&self, table: u64, code: u32) -> SyntaxClass {
        if table == 0 { Standard.class(0, code) } else { SyntaxClass::Symbol }
    }
    fn member(&self, set: u8, code: u32) -> bool {
        Standard.member(set, code)
    }
    fn varies(&self) -> bool {
        true
    }
    fn run(&self, at: usize) -> Run {
        let start = at / 13 * 13;
        if at < start + 2 { Run { table: 1, start, end: start + 2 } } else { Run { table: 0, start: start + 2, end: start + 13 } }
    }
}

fn assert_all_ways(pattern: (&str, bool, bool), t: &[u8], bounds: &[usize], origin: usize, limits: (usize, usize), point: usize) {
    for tables in [&Standard as &dyn Tables, &Striped] { assert_under(tables, pattern, t, bounds, origin, limits, point); }
}

fn assert_under(tables: &dyn Tables, (src, posix, fold): (&str, bool, bool), t: &[u8], bounds: &[usize], origin: usize, (lim_f, lim_b): (usize, usize), point: usize) {
    let Ok(pat) = regex_compile(src, posix, fold) else { return; };
    let (ref_f, ref_b, ref_l) = every_start(|| (
        re_search(&pat, t, origin, (lim_f - origin).cast_signed(), tables, point),
        re_search(&pat, t, origin, -(origin - lim_b).cast_signed(), tables, point),
        re_match(&pat, t, origin, t.len(), tables, point),
    ));
    let what = || format!("{src:?} p={posix} f={fold} o={origin} l={lim_f},{lim_b} striped={}", tables.varies());
    let run = |way: &str| {
        // One for all windows, as a search over a buffer has.
        let whole = Whole { text: t, facts: &Facts::new(tables), point };
        assert_eq!(chunked_fwd(&pat, &whole, bounds, origin, lim_f), ref_f, "FWD {way} {}", what());
        assert_eq!(chunked_bwd(&pat, &whole, bounds, origin, lim_b), ref_b, "BWD {way} {}", what());
        assert_eq!(chunked_look(&pat, &whole, bounds, origin), ref_l, "LOOK {way} {}", what());
    };
    run("as used");
    every_start(|| run("every start"));
    allowing(Some(0), || run("lockstep"));
}

#[test]
fn fixed_splits_1b_7b_32k_agree() {
    let pats = [
        "a+", "a+b\\|a", "a.*?b", "a\\|aa", "foo\\b", "foo\\B", "foo$", "foo\\'", "\\`foo", "^foo",
        "\\=foo", "\\<word\\>", "\\_<sym\\_>", "\\(a+\\)\\1", "foobar", "\\(catch\\|throw\\|require\\)",
        "a*a*a*b", "é+", "→$", "\\bw[a-z]*", "^$", "[[:word:]]+", "\\(?:foo\\|bar\\)*baz",
        "[^a-z\n]+$", "\\s(+[^)]*\\s)", "",
    ];
    let b = "foo word foobar aaaab aaaa foo_bar sym_1 catch throw require ééé→\nfoo\n\n(hello world) aaab".as_bytes();
    for step in [1usize, 7] {
        let bounds = split_bounds(b, || step);
        for &pat in &pats {
            for posix in [false, true] {
                for fold in [false, true] {
                    for &o in &[0, 4, 15, b.len() / 2, b.len()] {
                        let o = floor_b(b, o);
                        assert_all_ways((pat, posix, fold), b, &bounds, o, (b.len(), 0), o);
                        assert_all_ways((pat, posix, fold), b, &bounds, o, (ceil_b(b, o + 31), floor_b(b, o.saturating_sub(31))), 4);
                    }
                }
            }
        }
    }
    let big = format!("{}foobar{}aaaab\nfoo", "x".repeat(32_765), "y".repeat(32_764));
    let (bb, b32) = (big.as_bytes(), split_bounds(big.as_bytes(), || 32 * 1024));
    assert!(b32.len() >= 3);
    for &pat in &["foobar", "a+b\\|a", "foo\\b", "foo\\B", "foo\\'", "^foo", "a+b", "\\(a+\\)\\1"] {
        assert_all_ways((pat, false, false), bb, &b32, 0, (bb.len(), 0), 32_765);
        assert_all_ways((pat, false, false), bb, &b32, bb.len(), (bb.len(), 0), 32_765);
        assert_all_ways((pat, true, false), bb, &b32, 32_760, (bb.len(), 0), 32_765);
    }
    // REGEX-01: earlier longer alternative straddling the seam vs later shorter prefix hit
    // inside the chunk, ending exactly at the horizon, or surviving a longer near-miss.
    let pat = "\\(abcdefghijklMNOP\\)\\|\\(cdefgh\\)";
    for (pad, mid) in [(32_755, "abcdefghijklMNOP"), (32_760, "abcdefghijklMNOP"), (32_760, "abcdefghijklMNOx")] {
        let s = format!("{}{mid}{}", "z".repeat(pad), "z".repeat(32_768));
        let (sb, s32) = (s.as_bytes(), split_bounds(s.as_bytes(), || 32 * 1024));
        for fold in [false, true] {
            assert_all_ways((pat, false, fold), sb, &s32, 0, (sb.len(), 0), 0);
            assert_all_ways((pat, true, fold), sb, &s32, 0, (sb.len(), 0), 0);
        }
    }
}

fn first_lisp_string(line: &str) -> Option<String> {
    let (bytes, mut i, mut out) = (line.as_bytes(), line.find('"')? + 1, String::new());
    while i < bytes.len() {
        match bytes[i] {
            b'"' => return Some(out),
            b'\\' => {
                i += 1;
                match *bytes.get(i)? {
                    b'n' => out.push('\n'),
                    b't' => out.push('\t'),
                    b'\\' => out.push('\\'),
                    b'"' => out.push('"'),
                    c => { out.push('\\'); out.push(c as char); }
                }
                i += 1;
            }
            _ => { let ch = line[i..].chars().next()?; out.push(ch); i += ch.len_utf8(); }
        }
    }
    None
}

fn load_corpus_patterns() -> Vec<String> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).parent().and_then(|p| p.parent()).unwrap();
    let mut pats = Vec::new();
    if let Ok(src) = std::fs::read_to_string(root.join("crates/romacs-regex/tests/fixtures/TESTS")) {
        for line in src.lines() {
            let p: Vec<&str> = line.splitn(3, ':').collect();
            if p.len() == 3 && !p[1].is_empty() && !p[1].contains("(.*)*") { pats.push(p[1].into()); }
        }
    }
    if let Ok(src) = std::fs::read_to_string(root.join("crates/romacs-regex/tests/fixtures/regex-emacs-tests.el")) {
        for line in src.lines().filter(|l| l.contains("string-match") || l.contains("looking-at") || l.contains("re-search")) {
            if let Some(q) = first_lisp_string(line) && !q.is_empty() && q.len() <= 64 { pats.push(q); }
        }
    }
    for rel in ["lisp/languages/lisp-mode.el", "lisp/org/org.el", "lisp/languages/python.el", "lisp/editing/simple.el"] {
        if let Ok(src) = std::fs::read_to_string(root.join(rel)) {
            pats.extend(src.lines().map(str::trim)
                .filter(|t| t.starts_with("(\"") || t.contains("re-search-forward \"") || t.contains("looking-at \""))
                .filter_map(first_lisp_string).filter(|q| !q.is_empty() && q.len() <= 96).take(30));
        }
    }
    pats.sort();
    pats.dedup();
    pats.into_iter().filter(|p| regex_compile(p, false, false).is_ok()).collect()
}

#[test]
fn randomized_split_points_over_gnu_corpus_and_font_lock_agree() {
    let pats = load_corpus_patterns();
    assert!(pats.len() >= 80, "expected >= 80 corpus patterns, got {}", pats.len());
    let haystacks = [
        "defun foo-bar (x y)\n  \"docstring with word_1 and 'sym\"\n  (let ((a 123) (b \"abc\\n\"))\n    (when (and x y) (catch 'done (throw 'done (+ a 1)))))\n* Heading :tag1:tag2:\n** TODO [#A] Task <2026-12-04 Fri>\n# comment def class return\naaabbbccc éé→→ foo_bar 12345\n",
        "abbbc aabbbcc xx yy zz :a:b: (foo) [bar] {baz}\n^start middle end$\nword1 word2_word3\n",
    ];
    let mut seed = 0x5EED_CAFE_1234_5678u64;
    for (idx, pat) in pats.iter().enumerate() {
        let t = haystacks[idx % haystacks.len()].as_bytes();
        let bounds = split_bounds(t, || 1 + (lcg(&mut seed) % 19));
        let origin = floor_b(t, lcg(&mut seed) % (t.len() + 1));
        let point = floor_b(t, lcg(&mut seed) % (t.len() + 1));
        assert_all_ways((pat, idx % 7 == 0, idx % 3 == 1), t, &bounds, origin, (t.len(), 0), point);
        assert_all_ways((pat, idx % 7 == 0, idx % 3 == 1), t, &bounds, origin, (ceil_b(t, origin + 29), floor_b(t, origin.saturating_sub(29))), origin);
    }
}

/// What a search has learnt of a place holds in one window of one text. The
/// next window, or the next search with the same storage, has another there.
#[test]
fn what_failed_in_one_window_is_open_in_the_next() {
    let place = |found: Option<crate::Found>| found.map(|found| (found.start, found.end));
    let window = |text| Window { text, stop: 4, more: false, base: 0, facts: None, mark: 0, quit: &|| false };
    // One that goes on in lockstep, and one whose leading loop fails.
    for (source, how) in [(r"\(?:a\|a\)*[c;]", Some(0)), (r"[ab]*[c;]", Some(1))] {
        let pattern = regex_compile(source, false, false).expect("compiles");
        for renewed in [false, true] {
            let mut search = Search::default();
            search.matcher().allowance = how;
            assert_eq!(search.find(&pattern, window(b"aabb"), 0, 3), Ok(None));
            if renewed { search.renew(); }
            let found = search.find(&pattern, window(b"dacb"), 0, 3).expect("an answer");
            assert_eq!(place(found), Some((1, 3)), "{source} {how:?} renewed {renewed}");
        }
    }
}

/// The leading loop fails wherever the last start's was entered, but only
/// if nothing before it can tell the starts apart.
#[test]
fn an_anchored_run_leaves_where_a_later_start_failed() {
    for (source, text, at) in [(r"^[^b]+\_<a", "cc\nac", Some(0)), (r"^[^b]*\_<a", "cc\nxac", None), (r"\_<[^b]+-a", "x-a-c", Some(0))] {
        let pattern = regex_compile(source, false, false).expect("compiles");
        let search = || find(&pattern, text.as_bytes(), text.len(), -text.len().cast_signed(), &Standard, 0, false).expect("an answer");
        let found = search();
        assert_eq!(found, every_start(search), "{source}");
        assert_eq!(found.map(|(at, _)| at), at, "{source}");
    }
}

/// The first turn here leaves no exit to try, the second hundreds: what those
/// show is no news of the starts between the two.
#[test]
fn a_later_turn_tells_nothing_of_the_starts_before_it() {
    let pattern = regex_compile(r"\(?:[ab]*\(?:xy\|y[ab]+\|bc\)\)+;", false, false).expect("compiles");
    let text = format!("xy{};", "b".repeat(600));
    let found = find(&pattern, text.as_bytes(), 0, text.len().cast_signed(), &Standard, 0, false).expect("an answer");
    assert_eq!(found.map(|(at, registers)| (at, registers.end[0])), Some((1, 603)));
}

/// Backward too, a start whose text goes on past the limit is no failure,
/// even if the caller's slice shows some of it.
#[test]
fn a_backward_filter_stops_at_the_limit() {
    for (source, text, start, stop) in [(r"abc", "xxabc", 2, 4), (r"b\{2,\}", "axk", 2, 2), (r"\sw+", " !!", 1, 1), (r"\(?:a\|b\)c", "xacx", 2, 2)] {
        let pattern = regex_compile(source, false, false).expect("compiles");
        let search = || find_within(&pattern, text.as_bytes(), start, -start.cast_signed(), (stop, true), &Standard, 0);
        assert_eq!(search(), Err(Stop::More(start)), "{source}");
        assert_eq!(every_start(search), Err(Stop::More(start)), "{source}");
    }
}
