//! Holds each long native loop to the quit rule (AGENTS.md: a Rust loop that
//! quit cannot reach is a stall): it polls (`Vm::native_poll`, or the probe
//! `NativeStop::due` a loop without the VM asks), or says why it need not,
//! with `// NOPOLL: BOUND` in the comment lines directly above its loop.
//!
//! Which loops are long is decided by measurement, not by reading: a loop
//! is long once the safepoint-gap probe (feature `safepoint-gap-probe`,
//! `crates/romacs-vm/src/gap_probe.rs`) charged a span over 50 ms to its
//! primitive on the corpus workloads with 10-100 MB inputs, or once it was
//! known to be (`LONG`'s comments say which). Each is named here by its file
//! and the text of the function holding it, and that function's body must
//! poll or carry a `// NOPOLL:`. A new long loop is found by running the
//! probe again; this test keeps the known ones from losing their poll.
//!
//! Every `// NOPOLL:` in the crate's sources names a bound and stands above
//! a loop, so an annotation cannot outlive its loop.

#[path = "support/brackets.rs"]
mod brackets;
#[path = "support/rust_tokens.rs"]
mod rust_tokens;
#[path = "support/source_files.rs"]
mod source_files;
#[path = "support/vm_root.rs"]
mod vm_root;
use std::path::PathBuf;

/// The long loops: a file under `crates/romacs-vm/src` and the text that
/// opens the function holding the loop.
const LONG: &[(&str, &str)] = &[
    // Named in the design (l1/DESIGN.md §4) and measured by the probe.
    ("syntax_scan.rs", "fn run(&mut self, state: &mut ParseState"),
    ("syntax_scan.rs", "fn forw_run(&self"),
    ("syntax_scan.rs", "fn back_comment(&mut self"),
    ("syntax_scan.rs", "fn find_defun_start(&mut self"),
    ("syntax_scan/lists.rs", "fn comments_forward(&mut self"),
    ("syntax_scan/lists.rs", "fn comments_backward(&mut self"),
    ("syntax_scan/lists.rs", "pub(crate) fn backward_prefix_chars(&mut self"),
    ("syntax_scan/lists.rs", "pub(crate) fn lists(&mut self"),
    ("prim/leaf/json/parser.rs", "fn parse(&mut self, whole: bool, truncated: bool)"),
    ("prim/leaf/json/parser.rs", "pub(super) fn scan_prefix_complete("),
    ("prim/leaf/json.rs", "fn append_json_window("),
    ("prim/leaf/json.rs", "fn json_out(&mut self"),
    ("digest.rs", "pub(crate) fn digest_until("),
    ("digest.rs", "fn sha3("),
    ("prims/leaf_sequences.rs", "fn sort_native("),
    ("prims/leaf_sequences.rs", "fn sort_run<T>("),
    ("prims/leaf_sequences.rs", "fn sort_monotone_run<T>("),
    ("prims/leaf_sequences.rs", "fn merge_sort_runs<T: Copy>("),
    ("sqlite.rs", "fn watching<T>("),
    ("prim/leaf/sqlite.rs", "pub(crate) fn sqlite_execute("),
    ("prim/leaf/sqlite.rs", "pub(crate) fn sqlite_select("),
    ("treesit/native.rs", "pub(crate) fn parse_until("),
    ("treesit/query/execute.rs", "pub(super) fn matches<C: Cursor, N>("),
    // call_process_wait's rounds ask `look' for a quit before each park.
    ("prim/leaf/call_process_wait.rs", "fn look(cx: &mut Leaf<'_>,"),
    // Measured by the probe (a3/GAPS.md).
    ("prim/leaf/coding.rs", "fn encode_internal_plain("),
    ("prim/leaf/coding.rs", "fn coding_encode_tokens(&mut self"),
    ("prim/leaf/casing.rs", "pub(crate) fn case_mappings("),
    ("prim/leaf/casing/batch.rs", "fn apply_stepwise("),
    // romacs#345's: each reads before its change starts, or makes a new value.
    ("prim/leaf/casing.rs", "pub(crate) fn per_code_polled<T>("),
    ("prim/leaf/casing.rs", "fn region_codes(&mut self"),
    ("prim/leaf/casing.rs", "fn region_case_unibyte_fast(&mut self"),
    ("prim/leaf/casing.rs", "fn unibyte_case_span(&mut self"),
    ("prim/leaf/casing/batch.rs", "pub(super) fn stream_utf8_bulk_plan("),
    ("prim/leaf/casing/batch.rs", "pub(super) fn build_bulk_plan("),
    ("prim/leaf/casing/prep.rs", "fn map_point_byte_polled("),
    ("prim/leaf/casing/prep.rs", "fn remap_markers_polled("),
    ("prim/leaf/casing/prep.rs", "fn build_spliced_props_polled("),
    ("prim/leaf/casing/prep.rs", "fn collect_prop_runs_polled("),
    ("prim/leaf/charset.rs", "fn visit_charset_bytes("),
    ("prim/leaf/charset.rs", "fn collect_buffer_multibyte("),
    ("prim/leaf/charset.rs", "fn scan_multibyte_charsets("),
    ("prim/leaf/coding_safe.rs", "pub(crate) fn translation_dag("),
    ("prim/leaf/coding_safe.rs", "pub(crate) fn apply_translation_dag("),
    ("prim/leaf/coding_safe.rs", "pub(crate) fn translation_char_tables("),
    ("prim/leaf/coding_safe.rs", "pub(super) fn decode_utf16_tokens("),
    ("prim/leaf/coding_safe.rs", "pub(super) fn encode_utf16_tokens("),
    ("prim/leaf/json.rs", "fn json_out_cons(&mut self"),
    ("digest.rs", "fn pbkdf2_block<"),
    ("tails.rs", "fn reversed_characters<"),
    ("prim/leaf/subst_char.rs", "fn find_subst_hits("),
    ("prim/leaf/subst_char.rs", "fn build_subst_piece("),
    ("prim/leaf/subst_char.rs", "pub fn subst_char_write("),
    ("prim/leaf/width.rs", "fn bytes_width("),
    ("prim/leaf/width.rs", "fn multibyte_width("),
    ("prim/leaf/width.rs", "fn composed_width("),
    ("prim/leaf/width.rs", "fn sum_span_width("),
    ("prim/leaf/width.rs", "fn skip_chars("),
    ("prim/leaf/casing.rs", "fn case_convert_bytes("),
    ("prim/leaf/casing.rs", "fn case_convert_multibyte("),
    ("prims/capitalize.rs", "fn capitalize_unibyte("),
    ("prims/capitalize.rs", "fn capitalize_ascii("),
    ("prims/capitalize.rs", "fn capitalize_multibyte("),
    ("prim/leaf/skip_chars.rs", "pub fn skip_characters("),
    ("prims/fns_distance.rs", "fn common_prefix_u8_polled("),
    ("prims/fns_distance.rs", "fn common_suffix_u8_polled("),
    ("prims/fns_distance.rs", "fn decode_chars_polled("),
    ("prims/fns_distance.rs", "fn strip_affixes_u32_polled("),
    ("prims/fns_distance.rs", "fn myers_u8_polled("),
    ("prims/fns_distance.rs", "fn myers_multi_u8("),
    ("prims/fns_distance.rs", "fn myers_u32_polled("),
    ("prims/fns_distance.rs", "fn myers_multi_u32("),
    ("prims/compare_buffer.rs", "fn compare_buffer_substrings(cx"),
    ("prim/leaf/coding.rs", "fn coding_input("),
    ("prim/leaf/coding.rs", "fn coding_ascii_copy("),
    ("prims/completion.rs", "fn walk("),
    ("prims/completion.rs", "fn finish("),
    ("prim/leaf/skip_chars.rs", "fn parse("),
    ("prim/leaf/skip_chars.rs", "fn ranges("),
    ("prim/leaf/skip_chars.rs", "fn iso_class("),
    ("syntax_scan.rs", "fn char_quoted("),
    ("syntax_scan.rs", "fn line_start("),
    ("reader/parse/input.rs", "fn run(&mut self, keep:"),
    ("reader/build.rs", "fn string_literal("),
    ("prim/leaf/width.rs", "fn glyphs_width("),
    ("prim/leaf/width.rs", "fn composition_at("),
    ("prim/leaf/strings.rs", "fn string_order_polled("),
    ("prims/leaf_sequences.rs", "fn sort_strings("),
    ("prim/leaf/treesit/capture.rs", "fn ts_capture_matches("),
    ("prim/leaf/treesit/capture.rs", "fn ts_capture_run("),
    ("prim/leaf/treesit/capture.rs", "fn ts_capture_finish("),
    // Buffer motion and forward character-property queries supply the
    // poll to the same loop. Check both suppliers as well as that loop.
    ("motion.rs", "fn hidden_run_end_in("),
    ("annotation_primitives/changes.rs", "fn next_char_change("),
    ("annotation_primitives/changes.rs", "fn next_value_change_with<"),
    ("annotation_primitives/changes.rs", "fn previous_char_change("),
    ("annotation_primitives/runs.rs", "fn find_property_run("),
    // 500 rows a call from a list, any number from Lisp.
    ("prim/leaf/insert_rows/print.rs", "fn print_rows_until("),
    ("prim/leaf/match_rows.rs", "fn matching_rows("),
    // Lists, vectors, records, char-tables and propertized strings share one loop.
    ("reader/parse.rs", "fn sequence(&mut self, kind: Sequence"),
];

/// What a poll looks like in a loop's function.
const POLLS: &[&str] = &["native_poll", "kernel_poll", ".due()", "stop_due()", "self.poll()", "poll(self)?", "self.poll_counted(", "pass.check()", "pass.goes_on(", "stop()", "native_stop_due()"];

const MARK: &str = "// NOPOLL:";

fn polls(body: &str) -> bool {
    body.lines().any(|line| {
        let code = line.split_once("//").map_or(line, |(code, _)| code);
        POLLS.iter().any(|poll| code.contains(poll))
    })
}

#[test]
fn a_second_pass_does_not_poll() {
    let source = std::fs::read_to_string(src().join("prims/completion.rs")).unwrap();
    let walk = body(&source, "fn walk(").unwrap();
    assert!(!polls(&walk.replace("Leaf::native_poll", "other")));
}

fn src() -> PathBuf {
    vm_root::vm_root().join("src")
}

/// The body of the function SOURCE opens at OPENER: from its first `{` to
/// the brace that closes it, comments and strings counted as code (the
/// files named here keep their braces balanced in both).
fn body<'a>(source: &'a str, opener: &str) -> Option<&'a str> {
    let at = source.find(opener)?;
    let open = at + source[at..].find('{')?;
    let mut depth = 0usize;
    for (i, c) in source[open..].char_indices() {
        match c {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 { return Some(&source[at..=open + i]); }
            }
            _ => {}
        }
    }
    None
}

#[test]
fn every_long_loop_polls_or_names_its_bound() {
    let mut wrong = Vec::new();
    for &(file, opener) in LONG {
        let Ok(source) = std::fs::read_to_string(src().join(file)) else {
            wrong.push(format!("{file}: no such file"));
            continue;
        };
        if source.matches(opener).count() != 1 {
            wrong.push(format!("{file}: `{opener}` opens {} functions, not one", source.matches(opener).count()));
            continue;
        }
        let Some(body) = body(&source, opener) else {
            wrong.push(format!("{file}: `{opener}` has no body"));
            continue;
        };
        if !polls(body) && !body.contains(MARK) {
            wrong.push(format!("{file}: `{opener}` neither polls nor says `{MARK} BOUND`"));
        }
    }
    assert!(wrong.is_empty(), "long loops off the quit rule:\n{}", wrong.join("\n"));
}

#[test]
fn every_nopoll_names_a_bound_above_a_loop() {
    let mut wrong = Vec::new();
    for path in source_files::under(&src(), Some("rs")) {
        let source = std::fs::read_to_string(&path).expect("a source file");
        let lines: Vec<&str> = source.lines().collect();
        for (i, line) in lines.iter().enumerate() {
            let Some(bound) = line.trim_start().strip_prefix(MARK) else { continue };
            let place = format!("{}: `{}`", path.strip_prefix(src()).unwrap_or(&path).display(), line.trim());
            if bound.trim().is_empty() { wrong.push(format!("{place}: no bound")); }
            // The first line past the comment run is the loop it stands over.
            let next = lines[i + 1..].iter().map(|l| l.trim_start()).find(|l| !l.starts_with("//"));
            let looped = next.is_some_and(|l| ["loop", "while ", "for "].iter().any(|k| l.starts_with(k)));
            if !looped { wrong.push(format!("{place}: stands above no loop")); }
        }
    }
    assert!(wrong.is_empty(), "stale or empty NOPOLL annotations:\n{}", wrong.join("\n"));
}

/// Each outer scan needs its own poll. Inner loops (e.g. the bytes of
/// one character) share the outer scan's poll.
fn unpolled_scans(code: &[rust_tokens::Token]) -> usize {
    use rust_tokens::Token::{Ident, Punct};
    let close = brackets::matches(code);
    let mut missing = 0;
    let mut end = 0;
    for (i, token) in code.iter().enumerate() {
        if i < end || !matches!(token, Ident(word) if matches!(word.as_str(), "for" | "while" | "loop")) {
            continue;
        }
        let open = code[i..].iter().position(|t| *t == Punct('{')).expect("loop body");
        end = close[i + open].expect("balanced loop");
        let checked = code[i..end].windows(4).any(|w| matches!(w,
            [Ident(pass), Punct('.'), Ident(method), Punct('(')]
            if pass == "pass" && matches!(method.as_str(), "check" | "goes_on")));
        if !checked { missing += 1; }
    }
    missing
}

/// Catch byte and token scans in new codecs as well as the measured loops.
/// Match calls in code, never comments, strings or reads of pass.stopped.
fn unchecked_codecs(source: &str) -> Vec<&str> {
    use rust_tokens::Token::{Ident, Punct};
    let mut missing = Vec::new();
    for (at, _) in source.match_indices("fn ") {
        let Some((name, _)) = source[at + 3..].split_once('(') else { continue };
        if !["detect_", "coding_encode_", "coding_decode_"].iter().any(|prefix| name.starts_with(prefix)) {
            continue;
        }
        let Some(function) = body(&source[at..], "fn ") else { continue };
        let code = rust_tokens::tokens(function);
        let signature = code.split(|t| *t == Punct('{')).next().unwrap();
        let input = signature.windows(5).any(|w| matches!(w,
            [Ident(input), Punct(':'), Punct('&'), Punct('['), Ident(kind)]
            if matches!(input.as_str(), "bytes" | "tokens") && matches!(kind.as_str(), "u8" | "CodingToken"))
            || matches!(w, [Ident(input), Punct(':'), Ident(vec), Punct('<'), Ident(kind)]
                if input == "tokens" && vec == "Vec" && kind == "CodingToken"));
        if input && unpolled_scans(&code) > function.lines().filter(|line| line.trim_start().starts_with(MARK)).count() {
            missing.push(name);
        }
    }
    missing
}

#[test]
fn codec_loops_poll_the_conversion_pass() {
    let leaf = src().join("prim/leaf");
    let mut files = source_files::under(&leaf.join("coding"), Some("rs"));
    files.extend([leaf.join("coding.rs"), leaf.join("coding_safe.rs")]);
    for file in files {
        let source = std::fs::read_to_string(&file).unwrap();
        let missing = unchecked_codecs(&source);
        assert!(missing.is_empty(), "{}: no Pass poll or explained bound in {missing:?}", file.display());
    }
}
