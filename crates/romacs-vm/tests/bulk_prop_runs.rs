//! `buffer::bulk_runs`: property runs written at once against written one by
//! one, what they keep through a collection and a quit, and their cost; the
//! coordinate mapper and chunk streams that build them.

use romacs_vm::{QuitSignal, Vm};
use std::fmt::Write as _;
use std::sync::Arc;

struct Rng(u64);

impl Rng {
    fn gen_range(&mut self, upper: usize) -> usize {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        usize::try_from((self.0 >> 16) % u64::try_from(upper).unwrap()).unwrap()
    }
}

fn value(vm: &mut Vm, source: &str) -> String {
    vm.eval_source(source).unwrap().display().unwrap()
}

/// A buffer NAME of TEXT, current and as `with-silent-modifications` has it.
fn silent_buffer(vm: &mut Vm, name: &str, text: &str) {
    value(vm, &format!("(progn (set-buffer (get-buffer-create {name:?})) (insert {text:?}) (setq buffer-undo-list t inhibit-modification-hooks t inhibit-read-only t))"));
}

const PLISTS_FN: &str = "(defun bpr-plists ()
  (let ((out nil) (p (point-min)) (z (point-max)))
    (while (< p z)
      (push (text-properties-at p) out)
      (setq p (1+ p)))
    (nreverse out)))";

fn lisp_val_expr(spec: &str) -> String {
    if spec == "nil" || spec == "t" {
        return spec.to_owned();
    }
    if let Some(num) = spec.strip_prefix('#') {
        return num.to_owned();
    }
    format!("'{spec}")
}

const KEY_POOL: [&str; 7] = ["face", "invisible", "font-lock-multiline", "org-fold-outline", "help-echo", "foo", "bar"];
const VAL_POOL: [&str; 8] = ["nil", "t", "bold", "italic", "org-level-1", "org-level-2", "#1", "#42"];

fn setup_fuzz_vms(rng: &mut Rng, text: &str, populate_existing: bool, n_chars: usize) -> (Vm, Vm) {
    let (mut vm_bulk, mut vm_ref) = (Vm::new(), Vm::new());
    for vm in [&mut vm_bulk, &mut vm_ref] {
        value(vm, PLISTS_FN);
        silent_buffer(vm, "t", text);
    }
    if populate_existing {
        let mut setup = String::from("(progn ");
        for _ in 0..24 {
            let a = rng.gen_range(n_chars);
            let b = a + 1 + rng.gen_range(n_chars - a);
            let k = KEY_POOL[rng.gen_range(KEY_POOL.len())];
            let v = VAL_POOL[1 + rng.gen_range(VAL_POOL.len() - 1)];
            let _ = write!(setup, "(put-text-property {} {} '{k} {}) ", a + 1, b + 1, lisp_val_expr(v));
        }
        setup.push(')');
        vm_bulk.eval_source(&setup).unwrap();
        vm_ref.eval_source(&setup).unwrap();
    }
    (vm_bulk, vm_ref)
}

fn apply_sequential_oracle(
    vm_ref: &mut Vm,
    char_boundaries: &[usize],
    reg_c: (usize, usize),
    clear_keys: &[&str],
    spans: &[(usize, usize, usize, usize)],
    prop_pairs: &[(u16, u16)],
) {
    let mut seq = String::from("(progn ");
    if !clear_keys.is_empty() {
        let list = clear_keys.join(" ");
        let _ = write!(seq, "(remove-list-of-text-properties {} {} '({list})) ", reg_c.0 + 1, reg_c.1 + 1);
    }
    for &(b_start, b_end, p_start, p_end) in spans {
        let cs = char_boundaries.binary_search(&b_start).unwrap() + 1;
        let ce = char_boundaries.binary_search(&b_end).unwrap() + 1;
        for &(ki, vi) in &prop_pairs[p_start..p_end] {
            let (k, v) = (KEY_POOL[usize::from(ki)], VAL_POOL[usize::from(vi)]);
            if v == "nil" {
                let _ = write!(seq, "(remove-list-of-text-properties {cs} {ce} '({k})) ");
            } else {
                let _ = write!(seq, "(put-text-property {cs} {ce} '{k} {}) ", lisp_val_expr(v));
            }
        }
    }
    seq.push(')');
    vm_ref.eval_source(&seq).unwrap();
}

/// Compare `write_silent_prop_runs` character-by-character against sequential
/// `remove-list-of-text-properties` + `put-text-property` / removal on `nil`.
fn check_fuzz_case(seed: u64, text: &str, populate_existing: bool) {
    let mut rng = Rng(seed);
    let char_boundaries: Vec<usize> = text.char_indices().map(|(i, _)| i).chain(std::iter::once(text.len())).collect();
    let n_chars = char_boundaries.len() - 1;
    let (mut vm_bulk, mut vm_ref) = setup_fuzz_vms(&mut rng, text, populate_existing, n_chars);

    let reg_c_start = rng.gen_range(n_chars / 3 + 1);
    let reg_c_end = reg_c_start + 1 + rng.gen_range(n_chars - reg_c_start);
    let region = char_boundaries[reg_c_start]..char_boundaries[reg_c_end];

    let n_clear = rng.gen_range(4);
    let clear_keys: Vec<&str> = (0..n_clear).map(|_| KEY_POOL[rng.gen_range(KEY_POOL.len())]).collect();

    let (mut spans, mut prop_pairs, mut c_at) = (Vec::new(), Vec::new(), reg_c_start);
    while c_at < reg_c_end {
        if rng.gen_range(3) == 0 {
            c_at += 1 + rng.gen_range((reg_c_end - c_at).min(4));
            continue;
        }
        let c_end = (c_at + 1 + rng.gen_range((reg_c_end - c_at).min(6))).min(reg_c_end);
        let p_start = prop_pairs.len();
        for _ in 0..=rng.gen_range(3) {
            prop_pairs.push((
                u16::try_from(rng.gen_range(KEY_POOL.len())).unwrap(),
                u16::try_from(rng.gen_range(VAL_POOL.len())).unwrap(),
            ));
        }
        spans.push((char_boundaries[c_at], char_boundaries[c_end], p_start, prop_pairs.len()));
        c_at = c_end;
    }

    apply_sequential_oracle(&mut vm_ref, &char_boundaries, (reg_c_start, reg_c_end), &clear_keys, &spans, &prop_pairs);
    vm_bulk.test_bulk_write_props(Some("t"), region.clone(), &clear_keys, &KEY_POOL, &VAL_POOL, &spans, &prop_pairs).unwrap();

    assert_eq!(value(&mut vm_bulk, "(bpr-plists)"), value(&mut vm_ref, "(bpr-plists)"), "seed={seed} populate={populate_existing} region={region:?}");

    vm_bulk.test_bulk_write_props(Some("t"), region.clone(), &clear_keys, &KEY_POOL, &VAL_POOL, &spans, &prop_pairs).unwrap();
    let tick_before = value(&mut vm_bulk, "(buffer-modified-tick)");
    let (changed_fixed, _) = vm_bulk.test_bulk_write_props(Some("t"), region, &clear_keys, &KEY_POOL, &VAL_POOL, &spans, &prop_pairs).unwrap();
    let tick_after = value(&mut vm_bulk, "(buffer-modified-tick)");
    assert!(!changed_fixed, "fixed-point re-apply must report changed=false (seed={seed})");
    assert_eq!(tick_before, tick_after, "no-op bulk write must not bump buffer-modified-tick");
}

#[test]
fn fuzz_parity_ascii_and_multibyte_empty_and_populated() {
    let ascii = "The quick brown fox jumps over 12345 lazy dogs!\n* Heading :tag:\n";
    let utf8 = "αβγδε-日本語-🚀🎉-éàü-hello *Org* café-𐐷-end\n";
    for seed in 1..=30 {
        check_fuzz_case(seed, ascii, false);
        check_fuzz_case(seed + 1000, ascii, true);
        check_fuzz_case(seed + 2000, utf8, false);
        check_fuzz_case(seed + 3000, utf8, true);
    }
}

#[test]
fn indirect_buffers_narrowing_and_validation() {
    let mut vm = Vm::new();
    silent_buffer(&mut vm, "base", "0123456789abcdef");
    value(&mut vm, r#"(progn (put-text-property 1 17 'keep 'yes)
        (with-current-buffer (make-indirect-buffer (current-buffer) "ind" t) (narrow-to-region 5 13)))"#);
    let write = |vm: &mut Vm, name, region, span: (usize, usize)| vm.test_bulk_write_props(Some(name), region, &[], &["face"], &["bold"], &[(span.0, span.1, 0, 1)], &[(0, 0)]).map(|(changed, _)| changed);

    // Outside the narrowing nothing is written; inside it, the shared text is.
    for (region, span) in [(0..8, (4, 8)), (8..16, (8, 12))] {
        assert_eq!(write(&mut vm, "ind", region.clone(), span).unwrap_err(), "write_silent_prop_runs: region outside accessible range or off character boundary", "{region:?}");
    }
    assert_eq!(value(&mut vm, "(next-property-change 1)"), "nil");
    value(&mut vm, "(setq tick (buffer-modified-tick))");
    assert_eq!(write(&mut vm, "ind", 4..12, (4, 8)), Ok(true));
    assert_eq!(value(&mut vm, r#"(list (> (buffer-modified-tick) tick) (text-properties-at 1) (text-properties-at 4) (text-properties-at 5) (text-properties-at 9)
        (with-current-buffer "ind" (get-text-property 5 'face)))"#), "(t (keep yes) (keep yes) (face bold keep yes) (keep yes) bold)");

    // Refused where hooks or undo would see the write.
    for loud in ["(setq inhibit-modification-hooks nil)", "(setq inhibit-modification-hooks t buffer-undo-list nil)"] {
        value(&mut vm, loud);
        assert_eq!(write(&mut vm, "base", 0..4, (0, 4)).unwrap_err(), "write_silent_prop_runs requires `with-silent-modifications'", "{loud}");
    }

    silent_buffer(&mut vm, "mb", "aλz");
    let (order, inside) = ("spans must be ascending, disjoint, and within region", "span endpoint is not on a character boundary");
    for (spans, wrong) in [(&[(0, 2)][..], inside), (&[(2, 3)], inside), (&[(1, 3), (0, 1)], order), (&[(0, 3), (1, 4)], order)] {
        assert_eq!(vm.test_bulk_write_raw_spans(Some("mb"), 0..4, spans, "face", "bold").unwrap_err(), format!("write_silent_prop_runs: {wrong}"), "{spans:?}");
    }
    assert_eq!(value(&mut vm, "(next-property-change 1)"), "nil");
}

#[test]
fn syntax_table_updates_reach_scanner() {
    let mut vm = Vm::new();
    silent_buffer(&mut vm, "syntax", "q bc q x");
    value(&mut vm, r#"(setq syntax-propertize--done most-positive-fixnum parse-sexp-lookup-properties t bpr-delim (string-to-syntax "\""))"#);
    assert_eq!(value(&mut vm, "(scan-sexps 1 1)"), "2");
    vm.test_bulk_write_props(None, 0..8, &[], &["syntax-table"], &["@bpr-delim"], &[(0, 1, 0, 1), (5, 6, 0, 1)], &[(0, 0)]).unwrap();
    assert_eq!(value(&mut vm, "(scan-sexps 1 1)"), "7");
    vm.test_bulk_write_props(None, 0..8, &["syntax-table"], &[], &[], &[], &[]).unwrap();
    assert_eq!(value(&mut vm, "(scan-sexps 1 1)"), "2");
}

/// `test_byte_char_mapper` fails when a mapped coordinate is not `Text`'s.
#[test]
fn byte_char_mapper_agrees_with_the_text_across_chunks_and_encodings() {
    let mut vm = Vm::new();
    for (name, insert) in [
        ("empty", "nil"),
        ("ascii", "(insert (make-string 100000 ?x))"),
        // ASCII and 2 to 4 byte characters in several 32 KiB chunks.
        ("mixed", r#"(progn (insert (make-string 36000 ?a)) (dotimes (_ 2500) (insert "αβγ-日本語-🚀🎉-z\n")) (insert (make-string 40000 ?b)) (dotimes (_ 1200) (insert "é𐐷€x")))"#),
        ("raw", r#"(progn (insert "abc" (unibyte-string 128 200 255) "λ🚀") (dotimes (_ 200) (insert (unibyte-string 65 130 254 10))))"#),
    ] {
        vm.eval_source(&format!("(progn (set-buffer (get-buffer-create \"{name}\")) {insert})")).unwrap();
        let (len, chars, _, _) = vm.test_buffer_stats(Some(name)).unwrap();
        // Forwards, backwards and at random, inside characters and past the end.
        let mut rng = Rng(0xDEAD_BEEF);
        let step = len / 1500 + 1;
        let bytes: Vec<usize> = (0..=len + 10).step_by(step).chain((0..=len).rev().step_by(2 * step)).chain((0..500).map(|_| rng.gen_range(len + 10))).collect();
        let positions: Vec<i64> = bytes.iter().map(|&at| i64::try_from(at.min(chars + 10)).unwrap() - 3).collect();
        vm.test_byte_char_mapper(Some(name), &bytes, &positions).unwrap_or_else(|e| panic!("{name}: {e}"));
    }
}

/// A buffer's bytes streamed a chunk at a time: all, a range, up to a stop,
/// raw bytes in GNU's internal form, none on a quit.
#[test]
fn text_chunks_stream_the_buffers_bytes() {
    let mut vm = Vm::new();
    let text = vm.eval_source(r#"(progn (set-buffer (get-buffer-create "utf8"))
        (dotimes (i 2500) (insert (format "* Heading %04d αβγ 日本語 🚀\nbody line %d\n" i i))) (buffer-string))"#).unwrap().as_str().unwrap().to_owned();
    let (bytes, len) = (text.as_bytes(), text.len());
    let (all, chunks, done) = vm.test_stream_buffer_chunks(Some("utf8"), 0..len, None).unwrap();
    assert!(all == bytes && done && chunks >= 4, "{chunks} chunks");
    let within = text.char_indices().nth(10_000).unwrap().0..text.char_indices().nth(70_000).unwrap().0;
    let (part, _, done) = vm.test_stream_buffer_chunks(Some("utf8"), within.clone(), None).unwrap();
    assert!(done && part == bytes[within], "a subrange");
    let (part, visited, done) = vm.test_stream_buffer_chunks(Some("utf8"), 0..len, Some(1024)).unwrap();
    assert!(!done && visited < chunks && part == bytes[..part.len()], "stopped after {visited} of {chunks}");
    assert_eq!(vm.test_stream_buffer_chunks(Some("utf8"), 0..0, None).unwrap(), (vec![], 0, true));
    assert!(vm.test_stream_buffer_chunks(Some("utf8"), 0..text.find('α').unwrap() + 1, None).is_err(), "inside a character");

    // Among UTF-8, then one insertion, a slice that expands past what is visited at once (4 KiB).
    for (name, insert, unit) in [("raw", r#"(dotimes (_ 1500) (insert "hi" (unibyte-string 128 191 255) "é\n"))"#, &b"hi\xC0\x80\xC0\xBF\xC1\xBF\xC3\xA9\n"[..]),
                                 ("octets", "(insert (apply 'concat (make-list 1500 (unibyte-string 128 191 255))))", b"\xC0\x80\xC0\xBF\xC1\xBF")] {
        vm.eval_source(&format!("(progn (set-buffer (get-buffer-create {name:?})) {insert})")).unwrap();
        let raw = unit.repeat(1500);
        for range in [0..raw.len(), 5 * unit.len()..raw.len() - unit.len()] {
            let (part, _, done) = vm.test_stream_buffer_chunks(Some(name), range.clone(), None).unwrap();
            assert!(done && part == raw[range.clone()], "{name} {range:?}");
        }
    }

    let signal = Arc::new(QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    assert!(signal.interrupt());
    assert_eq!(vm.test_stream_buffer_chunks(Some("utf8"), 0..len, None).unwrap_err(), "quit");
}

#[test]
fn gc_stress_preserves_stored_values_and_uninterned_keys_across_compaction() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    silent_buffer(&mut vm, "gc-bulk", "0123456789abcdefghij");
    value(&mut vm, r#"(setq g-unint (make-symbol "ephemeral-prop") g-vec (vector "payload-str" (list 1 2 3) 'nested) g-cons (cons (copy-sequence "head") (copy-sequence "tail")))"#);
    let (changed, _) = vm.test_bulk_write_props(None, 0..20, &[], &["face", "@g-unint", "help-echo"], &["@g-vec", "@g-cons", "bold"],
        &[(0, 8, 0, 2), (8, 16, 2, 3)], &[(0, 0), (1, 1), (2, 2)]).unwrap();
    assert!(changed);

    // The text alone holds the key and values while garbage is made and
    // every object moves.
    value(&mut vm, "(setq g-vec nil g-cons nil g-unint nil)");
    for _ in 0..8 {
        value(&mut vm, "(let ((i 0)) (while (< i 200) (list (make-string 32 ?z) (vector i (1+ i))) (setq i (1+ i))))");
        vm.collect_compacting();
    }
    assert_eq!(value(&mut vm, "(let ((key (car (text-properties-at 1)))) (list (symbol-name key) (intern-soft (symbol-name key)) (car (cdr (text-properties-at 1))) (get-text-property 1 'face) (get-text-property 9 'help-echo)))"),
        r#"("ephemeral-prop" nil ("head" . "tail") ["payload-str" (1 2 3) nested] bold)"#);
}

#[test]
fn quit_mid_build_leaves_buffer_untouched_on_both_fast_and_merge_paths() {
    const RUNS: usize = 6_000;
    for populate in [false, true] {
        let mut vm = Vm::new();
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        silent_buffer(&mut vm, "qbuf", &"a".repeat(RUNS * 2));
        if populate { value(&mut vm, "(put-text-property 1 11 'keep 'orig)"); }
        value(&mut vm, "(set-buffer-modified-p nil)");
        let state = |vm: &mut Vm| (value(vm, "(list (buffer-modified-p) (buffer-modified-tick) (text-properties-at 1))"), vm.test_buffer_stats(None).unwrap());
        let before = state(&mut vm);
        assert!(before.0.starts_with("(nil ") && before.0.ends_with(if populate { " (keep orig))" } else { " nil)" }), "{}", before.0);

        let spans: Vec<_> = (0..RUNS).map(|i| (i * 2, i * 2 + 1, i % 2, i % 2 + 1)).collect();
        assert!(signal.interrupt());
        let error = vm.test_bulk_write_props(None, 0..RUNS * 2, &["face"], &["face"], &["bold", "italic"], &spans, &[(0, 0), (0, 1)]).unwrap_err();
        assert_eq!(error, "quit", "populate={populate}");
        assert_eq!(state(&mut vm), before, "populate={populate}");
    }
}

/// Writing many runs at once, over a buffer without properties and then one
/// with them, leaves what writing each does, in under half the instructions:
/// neither path's cost may grow with the runs already passed. The runs, their
/// values and the kept values each outnumber what a build holds before a
/// flush or in a cache (4,096), and the kept objects a chunk of handles (1,024).
#[test]
fn bulk_writes_of_many_runs_beat_writing_each() {
    const RUNS: usize = 30_001;
    const LINE: &str = "* TODO Heading αβγ :tag: body text for org line!!\n";
    // Linux's: macOS gives no thread an instruction counter, so there only the text is compared.
    let count = || if cfg!(target_os = "linux") { romacs_vm::host::instruction_count().expect("no instruction counter") } else { 0 };
    let (step, chars) = (LINE.len(), LINE.chars().count());
    let keys = ["face", "font-lock-multiline", "help-echo"];
    let spans: Vec<_> = (0..RUNS).map(|i| (i * step, i * step + 21, i * 3, i * 3 + 2 + (i + 1) % 2)).collect();
    let pairs: Vec<(u16, u16)> = (0..RUNS).flat_map(|i| [(0, u16::try_from(i % 5).unwrap()), (1, 5), (2, u16::try_from(6 + i).unwrap())]).collect();
    let [mut bulk, mut each] = [(); 2].map(|()| {
        let mut vm = Vm::new();
        vm.eval_source(&format!("(progn (dotimes (_ {RUNS}) (insert {LINE:?})) (setq buffer-undo-list t inhibit-modification-hooks t inhibit-read-only t))")).unwrap();
        vm
    });
    let runs = "(let ((p 1) (out nil)) (garbage-collect) (while p (setq out (cons (cons p (text-properties-at p)) out) p (next-property-change p))) out)";
    // The last line's properties after a collection, the newest first.
    for (tip, faces, last) in [(0, ["org-level-1", "org-level-2", "org-level-3", "org-todo", "org-done"], "(help-echo 30000 font-lock-multiline t face org-level-1)"),
                               (7, ["org-level-2", "org-level-3", "org-level-4", "org-done", "org-todo"], "(help-echo 30007 font-lock-multiline t face org-level-2 kept (30000))")] {
        let tips: Vec<String> = (0..RUNS).map(|i| format!("#{}", i + tip)).collect();
        let values: Vec<&str> = faces.into_iter().chain(["t"]).chain(tips.iter().map(String::as_str)).collect();
        let start = count();
        assert!(bulk.test_bulk_write_props(None, 0..RUNS * step, &keys, &keys, &values, &spans, &pairs).unwrap().0);
        let at_once = count() - start;
        let start = count();
        each.eval_source(&format!("(progn (remove-list-of-text-properties (point-min) (point-max) '(face font-lock-multiline help-echo))
            (let ((i 0) (faces [{}]))
              (while (< i {RUNS})
                (let* ((s (1+ (* i {chars}))) (e (+ s 18)))
                  (put-text-property s e 'face (aref faces (% i 5)))
                  (put-text-property s e 'font-lock-multiline t)
                  (when (= (% i 2) 0) (put-text-property s e 'help-echo (+ i {tip}))))
                (setq i (1+ i)))))", faces.join(" "))).unwrap();
        let one_by_one = count() - start;
        let [written, expected] = [&mut bulk, &mut each].map(|vm| value(vm, runs));
        assert!(written == expected, "runs differ at byte {:?} of their list, last first", written.bytes().zip(expected.bytes()).position(|(a, b)| a != b));
        assert_eq!(value(&mut bulk, &format!("(text-properties-at {})", (RUNS - 1) * chars + 1)), last);
        if cfg!(target_os = "linux") { assert!(at_once * 2 < one_by_one, "at once {at_once} instructions, one by one {one_by_one}"); }
        for vm in [&mut bulk, &mut each] {
            vm.eval_source(&format!("(dotimes (i {RUNS}) (put-text-property (1+ (* i {chars})) (1+ (* (1+ i) {chars})) 'kept (list i)))")).unwrap();
        }
    }
}
