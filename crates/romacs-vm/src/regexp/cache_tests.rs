//! The compiled-pattern cache across `modify-syntax-entry`: a pattern reads
//! a syntax table only while it matches, so it keeps its compilation; one
//! with a completion translation, which reads a case table's content, is
//! compiled again, against the tables as they are now.
use super::{PatternId, Translation};
use crate::Vm;

/// The pattern the cache holds for SOURCE: its id, which a compile of it
/// afresh does not share.
fn compiled(vm: &Vm, source: &str) -> Option<PatternId> {
    let cache = &vm.mutator_rest.regexp_cache;
    let slot = *cache.index.get(source.as_bytes())?.first()?;
    cache.entries[slot].as_ref().map(|e| PatternId { slot, serial: e.serial })
}

fn same(a: Option<&PatternId>, b: &PatternId) -> bool {
    a == Some(b)
}

/// A fresh syntax table inheriting the standard one, as `make-syntax-table` (Lisp) makes it.
const NEW_TABLE: &str = "(let ((table (make-char-table 'syntax-table))) (set-char-table-parent table (standard-syntax-table)) table)";

fn eval(vm: &mut Vm, source: &str) -> String {
    let value = vm.eval_source_raw(source).unwrap_or_else(|e| panic!("{source}: {e}"));
    vm.display(value).unwrap()
}

#[test]
fn an_unrelated_modify_syntax_entry_keeps_every_pattern() {
    let mut vm = Vm::new();
    eval(&mut vm, r#"(progn (string-match "foo[0-9]+" "x foo12") (string-match "\\sw+" "ab") (string-match "[[:word:]]+x" "abx"))"#);
    let plain = compiled(&vm, "foo[0-9]+").expect("compiled and cached");
    let syntax_at_match = compiled(&vm, "\\sw+").expect("compiled and cached");
    let word_class = compiled(&vm, "[[:word:]]+x").expect("compiled and cached");

    eval(&mut vm, &format!(r#"(modify-syntax-entry ?_ "w" {NEW_TABLE})"#));

    assert!(same(compiled(&vm, "foo[0-9]+").as_ref(), &plain), "a pattern that read no syntax table keeps its compilation");
    assert!(same(compiled(&vm, "\\sw+").as_ref(), &syntax_at_match), "`\\sw' reads the table only while it matches");
    assert!(same(compiled(&vm, "[[:word:]]+x").as_ref(), &word_class), "and so does a word class");
    assert_eq!(eval(&mut vm, r#"(string-match "foo[0-9]+" "x foo12")"#), "2");
}

#[test]
fn kept_and_recompiled_patterns_match_by_the_table_as_modified() {
    let mut vm = Vm::new();
    let ends = r#"(list (progn (string-match "\\sw+" "a_b") (match-end 0)) (progn (string-match "[[:word:]]+" "a_b") (match-end 0)))"#;
    eval(&mut vm, &format!("(set-syntax-table {NEW_TABLE})"));
    assert_eq!(eval(&mut vm, ends), "(1 1)", "`_' is symbol syntax");
    let kept = compiled(&vm, "\\sw+").expect("compiled and cached");

    eval(&mut vm, r#"(modify-syntax-entry ?_ "w")"#);

    assert_eq!(eval(&mut vm, ends), "(3 3)", "`_' is word syntax now, for both");
    assert!(same(compiled(&vm, "\\sw+").as_ref(), &kept), "the match-time pattern was not compiled again");
}

/// A kept pattern also answers by the table of the buffer it now searches.
#[test]
fn a_kept_pattern_matches_by_another_table() {
    let mut vm = Vm::new();
    let end = r#"(progn (string-match "\\sw+" "a_b") (match-end 0))"#;
    eval(&mut vm, &format!("(setq probe-plain {NEW_TABLE} probe-word {NEW_TABLE})"));
    eval(&mut vm, r#"(modify-syntax-entry ?_ "w" probe-word)"#);
    for (table, expected) in [("probe-plain", "1"), ("probe-word", "3"), ("probe-plain", "1")] {
        eval(&mut vm, &format!("(set-syntax-table {table})"));
        assert_eq!(eval(&mut vm, end), expected, "{table}");
    }
}

/// A completion translation folds by the canon table's effective ranges, its
/// parents' included, and a syntax table may be one of those parents: an edit
/// to that syntax table changes how completion folds case.
#[test]
fn a_syntax_edit_under_the_case_canon_recompiles_completion_patterns() {
    let mut vm = Vm::new();
    eval(&mut vm, r"(progn
  (setq probe-base (make-char-table 'case-table))
  (aset probe-base ?A ?a)
  (setq probe-syntax (make-char-table 'syntax-table))
  (set-char-table-parent probe-syntax probe-base)
  (aset probe-syntax ?A '(2))
  (setq probe-canon (make-char-table 'case-table))
  (set-char-table-parent probe-canon probe-syntax)
  (setq probe-case (copy-sequence (standard-case-table)))
  (set-char-table-extra-slot probe-case 1 probe-canon)
  (set-case-table probe-case))");
    let complete = r#"(let ((completion-ignore-case t) (completion-regexp-list '("A"))) (all-completions "" '("a")))"#;
    let before = eval(&mut vm, complete);
    eval(&mut vm, r#"(modify-syntax-entry ?A "@" probe-syntax)"#);
    let after = eval(&mut vm, complete);
    // What a pattern compiled afresh against the tables as they are now answers.
    vm.mutator_rest.regexp_cache.retain(|_| false);
    let fresh = eval(&mut vm, complete);
    assert_ne!(before, fresh, "the edit changes how completion folds ?A");
    assert_eq!(after, fresh, "the kept completion pattern answers as a fresh one");
}

/// A matcher keeps its patterns' ids across its tests; a pattern that left
/// the cache meanwhile, its slot now another pattern's, is compiled again,
/// never read from the slot.
#[test]
fn a_matcher_compiles_again_a_pattern_that_left_the_cache() {
    let mut vm = Vm::new();
    let pattern = vm.eval_source_raw(r#""foo[0-9]+""#).unwrap();
    let mut matcher = vm.string_matcher(&[pattern], Translation::None, None).ok().flatten().expect("a matcher, with no syntax properties");
    let hit = vm.eval_source_raw(r#""x foo12""#).unwrap();
    assert_eq!(vm.string_matcher_matches(&mut matcher, hit).ok(), Some(true));
    vm.mutator_rest.regexp_cache.retain(|_| false);
    eval(&mut vm, r#"(string-match "bar" "bar")"#);
    let hit = vm.eval_source_raw(r#""x foo12""#).unwrap();
    assert_eq!(vm.string_matcher_matches(&mut matcher, hit).ok(), Some(true), "the pattern compiled again");
    let miss = vm.eval_source_raw(r#""bar""#).unwrap();
    assert_eq!(vm.string_matcher_matches(&mut matcher, miss).ok(), Some(false), "not the slot's new pattern");
}

/// What SOURCE prints, and whether a search in it looked its pattern up by
/// its text.
fn by_text(vm: &mut Vm, source: &str) -> (String, bool) {
    super::BY_TEXT.set(0);
    let shown = eval(vm, source);
    (shown, super::BY_TEXT.get() != 0)
}

/// SOURCE, a search whose pattern means something else than in the search
/// before, prints FOUND each time: found by its text at first, and by its
/// object alone once the cache has seen it so.
fn settles(vm: &mut Vm, source: &str, found: &str) {
    let seen: Vec<_> = (0..4).map(|_| by_text(vm, source)).collect();
    assert!(seen.iter().all(|(shown, _)| shown == found), "{source}: {seen:?}");
    assert!(seen[0].1 && !seen[2].1 && !seen[3].1, "{source}: {seen:?}");
}

/// The same string object finds its pattern again without its text's hash,
/// but only while that is what a search of it now means.
#[test]
fn a_pattern_found_by_its_object_follows_what_the_search_reads() {
    let mut vm = Vm::new();
    eval(&mut vm, r#"(setq case-fold-search nil search-spaces-regexp nil pattern (copy-sequence "ab c"))"#);
    settles(&mut vm, r#"(string-match pattern "xab c")"#, "1");
    // Its text changes in place.
    eval(&mut vm, "(aset pattern 0 ?z)");
    settles(&mut vm, r#"(string-match pattern "ab c zb c")"#, "5");
    eval(&mut vm, "(aset pattern 0 ?a)");
    settles(&mut vm, r#"(string-match pattern "zb c ab c")"#, "5");
    // Case folds, and then does not.
    for (fold, found) in [("t", "0"), ("nil", "nil"), ("t", "0"), ("nil", "nil")] {
        settles(&mut vm, &format!(r#"(let ((case-fold-search {fold})) (string-match pattern "AB C"))"#), found);
    }
    // Its space stands for something else, which its own text never names.
    for _ in 0..2 {
        for _ in 0..3 {
            assert_eq!(by_text(&mut vm, r#"(let ((search-spaces-regexp "-+")) (string-match pattern "ab--c"))"#), ("0".into(), true));
        }
        assert_eq!(by_text(&mut vm, r#"(string-match pattern "ab--c")"#), ("nil".into(), false));
    }
    // The longest match, and the first.
    eval(&mut vm, r#"(setq pattern (copy-sequence "a\\|ab"))"#);
    for (search, end) in [("string-match", "1"), ("posix-string-match", "2"), ("string-match", "1")] {
        settles(&mut vm, &format!(r#"(progn ({search} pattern "ab") (match-end 0))"#), end);
    }
}

/// A pattern found by its object is set for each text's representation: a
/// character of a multibyte one spans bytes, a raw byte of a unibyte one is
/// itself.
#[test]
fn a_pattern_found_by_its_object_reads_either_representation() {
    let mut vm = Vm::new();
    eval(&mut vm, r#"(setq pattern (copy-sequence "^.x"))"#);
    let (multibyte, unibyte) = (r#"(string-match pattern "\u00e9x")"#, r#"(string-match pattern "\303\251x")"#);
    settles(&mut vm, multibyte, "0");
    for (search, found) in [(unibyte, "nil"), (multibyte, "0"), (unibyte, "nil"), (multibyte, "0")] {
        assert_eq!(by_text(&mut vm, search), (found.into(), false), "{search}");
    }
}
