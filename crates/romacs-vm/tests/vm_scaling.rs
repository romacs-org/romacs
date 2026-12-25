//! How the VM's own structures scale, by the evaluating thread's instruction
//! count at N and 4N (`support/scaling.rs`), and what that helper decides.
//! Bare VMs suffice, so a structure's growth is known in milliseconds. The
//! probes of `crates/romacs-vm-gui/harness/scaling` measure whole sessions.
//! A machine without the counter fails these tests: none passes unmeasured.
#[path = "support/scaling.rs"]
mod scaling;
use scaling::{Budget, Growth, HEAP_OFFSETS, MIN_WORK, Spec, Verdict, assert_scales, assess, evaluate, exponent, median_u64, slope};
#[cfg(target_os = "linux")]
use scaling::{assert_lisp_scales, measure_instructions, run};

/// SPEC's verdict on work that is WORK(size, offset), and the calls it took.
fn assessed(spec: &Spec, work: impl Fn(usize, usize) -> u64) -> (Verdict, Vec<(usize, usize)>) {
    let mut calls = Vec::new();
    let verdict = assess(spec, |n, offset| {
        calls.push((n, offset));
        work(n, offset)
    });
    (verdict, calls)
}

fn units(n: usize) -> u64 {
    u64::try_from(n).unwrap() * MIN_WORK
}

fn close(a: f64, b: f64) -> bool {
    (a - b).abs() < 1e-9
}

#[test]
fn growth_is_judged_as_the_live_harness_judges_it() {
    assert!(close(exponent(1_000_000, 4_000_000, 4), 1.0));
    assert!(close(exponent(1_000_000, 16_000_000, 4), 2.0));
    assert!(close(slope(1_000_000, 1_600_000, 100, 4, 20), 100.0));
    assert!(close(slope(1_600_000, 1_000_000, 100, 4, 20), -100.0), "work may shrink");
    assert_eq!([median_u64([3, 1, 2]), median_u64([2, 2, 9]), median_u64([5, 4, 4])], [2, 2, 4]);
    // Judged at three decimals, so 1.2504 is within 1.25 and 1.2506 is not.
    let spec = Spec::new("rounding", 100);
    assert!(matches!(evaluate(&spec, [1_000_000_000, 5_659_991_000]), Verdict::Pass(_)));
    assert!(matches!(evaluate(&spec, [1_000_000_000, 5_661_561_000]), Verdict::OverBudget(_)));
    // Exact decimal rounding matches Python round(): 48_330 / 6_000 = 8.054999... -> 8.05.
    let slope_spec = Spec::new("slope-rounding", 40).budget(Budget::Slope { max_per_unit: 8.05, steps: 50 });
    assert_eq!(evaluate(&slope_spec, [1_000_000, 1_048_330]), Verdict::Pass(Growth { work: [1_000_000, 1_048_330], figure: 8.05 }));
}

#[test]
fn too_little_work_is_refused_after_one_offset() {
    let spec = Spec::new("idle", 1);
    let (verdict, calls) = assessed(&spec, |_, _| MIN_WORK - 1);
    assert_eq!(verdict, Verdict::Refused { work: [MIN_WORK - 1; 2] });
    assert_eq!(calls, [(1, 0), (4, 0)]);
    assert_eq!(evaluate(&spec, [MIN_WORK, 0]), Verdict::Refused { work: [MIN_WORK, 0] });
}

#[test]
fn only_a_clear_pass_skips_the_other_offsets() {
    let every_offset: Vec<_> = HEAP_OFFSETS.iter().flat_map(|&offset| [(1, offset), (4, offset)]).collect();
    let linear = |n, _| units(n);
    let judge = |budget, work: &dyn Fn(usize, usize) -> u64| assessed(&Spec::new("sizes", 1).budget(budget), work);
    let (verdict, calls) = judge(Budget::Exponent(1.05), &linear);
    assert_eq!(verdict, Verdict::Pass(Growth { work: [MIN_WORK, 4 * MIN_WORK], figure: 1.0 }));
    assert_eq!(calls, every_offset[..2]);
    // Within budget, but by less than the margin.
    let (verdict, calls) = judge(Budget::Exponent(1.04), &linear);
    assert!(matches!(verdict, Verdict::Pass(_)));
    assert_eq!(calls, every_offset);
    let per_unit = |max_per_unit| Budget::Slope { max_per_unit, steps: 1 };
    assert_eq!(judge(per_unit(1.5e6), &linear).1, every_offset[..2]);
    let (verdict, calls) = judge(per_unit(1.2e6), &linear);
    assert!(matches!(verdict, Verdict::Pass(_)));
    assert_eq!(calls, every_offset);
    // One unlucky heap layout does not decide, two do.
    let unlucky = |bad: usize| move |n, offset| if n == 4 && offset <= bad { units(16) } else { units(n) };
    assert!(matches!(judge(Budget::Exponent(1.25), &unlucky(0)).0, Verdict::Pass(_)));
    assert!(matches!(judge(Budget::Exponent(1.25), &unlucky(1000)).0, Verdict::OverBudget(_)));
}

#[test]
#[should_panic(expected = "square: work_n=1000000 at 1, work_kn=16000000 at 4, exponent 2 OVER budget 1.25")]
fn growth_over_budget_fails_with_its_figures() {
    assert_scales(&Spec::new("square", 1), |n, _| units(n * n));
}

/// The counter sees a real quadratic loop, and the verdict is its exponent.
#[cfg(target_os = "linux")]
#[test]
fn a_quadratic_loop_is_over_budget() {
    let square = |n: usize| (0..n).for_each(|i| (0..n).for_each(|j| { std::hint::black_box(i ^ j); }));
    let (verdict, calls) = assessed(&Spec::new("loop", 1000), |n, _| measure_instructions(|| square(n)).1);
    let Verdict::OverBudget(growth) = verdict else { panic!("{verdict:?}") };
    assert!((1.95..=2.05).contains(&growth.figure), "{growth:?}");
    assert_eq!(calls.len(), 6);
}

/// Assert that BODY, Lisp run after SETUP, scales as SPEC says: both forms
/// see the size as `n`.
#[cfg(target_os = "linux")]
#[track_caller]
fn assert_forms_scale(spec: &Spec, setup: &str, body: &str) {
    let at = |form: &str, n: usize| format!("(let ((n {n})) {form})");
    assert_lisp_scales(spec, |vm, n| run(vm, &at(setup, n)), |vm, n| run(vm, &at(body, n)));
}

/// Sets `names` to N distinct strings.
#[cfg(target_os = "linux")]
const NAMES: &str = "(progn (setq names nil) (dotimes (i n) (setq names (cons (format \"scaling-%d\" i) names))))";

/// Makes N lines of prose the current buffer's text, point at its start.
#[cfg(target_os = "linux")]
const LINES: &str = "(progn (set-buffer (get-buffer-create \"scaling\"))
    (dotimes (i n) (insert (format \"line %d of some ordinary prose text, about sixty bytes\\n\" i)))
    (goto-char (point-min)))";

#[cfg(target_os = "linux")]
#[test]
fn buffers_create_lookup_kill_scales_linearly() {
    assert_forms_scale(&Spec::new("buffers", 300), NAMES,
        "(progn (dolist (name names) (get-buffer-create name))
                (dolist (name names) (get-buffer name))
                (length (buffer-list))
                (dolist (name names) (kill-buffer name)))");
}

#[cfg(target_os = "linux")]
#[test]
fn overlays_insert_and_query_scales_linearly() {
    assert_forms_scale(&Spec::new("overlays", 500), LINES,
        "(let ((overlays nil))
           (dotimes (_ n)
             (let ((o (make-overlay (point) (line-end-position))))
               (overlay-put o 'face 'bold)
               (setq overlays (cons o overlays)))
             (forward-line 1))
           (goto-char (point-min))
           (dotimes (_ n)
             (overlays-at (point))
             (overlays-in (point) (line-end-position))
             (forward-line 1))
           (dolist (o overlays) (move-overlay o (overlay-start o) (1+ (overlay-start o))))
           (dolist (o overlays) (delete-overlay o)))");
}

#[cfg(target_os = "linux")]
#[test]
fn markers_insert_and_delete_scales_linearly() {
    assert_forms_scale(&Spec::new("markers", 2000), &format!("(let ((n 200)) {LINES})"),
        "(let ((size (buffer-size)) (markers nil))
           (dotimes (i n) (setq markers (cons (copy-marker (1+ (% (* i 7919) size))) markers)))
           (dotimes (i 100) (goto-char (1+ (% (* i 104729) (buffer-size)))) (insert \"x\"))
           (dolist (m markers) (marker-position m))
           (dolist (m markers) (set-marker m nil)))");
}

#[cfg(target_os = "linux")]
#[test]
fn text_properties_write_and_scan_scales_linearly() {
    assert_forms_scale(&Spec::new("text properties", 1000), LINES,
        "(progn
           (dotimes (i n)
             (put-text-property (point) (line-end-position) 'face (if (= 1 (% i 2)) 'bold 'italic))
             (forward-line 1))
           (goto-char (point-min))
           (dotimes (_ n) (get-text-property (point) 'face) (forward-line 1))
           (let ((pos (point-min)))
             (while (setq pos (next-single-property-change pos 'face)))))");
}

#[cfg(target_os = "linux")]
#[test]
fn hash_table_eq_and_equal_scales_linearly() {
    assert_forms_scale(&Spec::new("hash tables", 5000), NAMES,
        "(dolist (table (list (make-hash-table :test 'eq) (make-hash-table :test 'equal)))
           (dolist (key names) (puthash key t table))
           (dolist (key names) (gethash key table))
           (dolist (key names) (remhash key table)))");
}

#[cfg(target_os = "linux")]
#[test]
fn obarray_intern_scales_linearly() {
    assert_forms_scale(&Spec::new("obarray", 5000), NAMES,
        "(progn (dolist (name names) (intern name)) (dolist (name names) (intern-soft name)))");
}

/// An edit near the top, then the state at the end: the edited leaf is
/// scanned again and the summaries of the rest are composed, so N lines
/// cost nearly nothing. A scan of the text after each edit is linear.
#[cfg(target_os = "linux")]
#[test]
fn syntax_summaries_edit_and_scan_scales_linearly() {
    let setup = "(progn (set-buffer (get-buffer-create \"scaling\"))
        (let ((table (make-char-table 'syntax-table)))
          (set-char-table-parent table (standard-syntax-table))
          (dolist (entry '((?/ . \". 124b\") (?* . \". 23\") (?\\n . \"> b\") (?\\\" . \"\\\"\") (?\\\\ . \"\\\\\")))
            (modify-syntax-entry (car entry) (cdr entry) table))
          (set-syntax-table table))
        (dotimes (i n) (insert (format \"int f%d(int a) { /* (c */ return a + \\\"s(\\\" + %d; } // d {\\n\" i i)))
        (parse-partial-sexp (point-min) (point-max)))";
    assert_forms_scale(&Spec::new("syntax summaries", 2000).budget(Budget::Exponent(0.5)), setup,
        "(dotimes (_ 20) (goto-char 100) (insert \"x\") (parse-partial-sexp (point-min) (point-max)))");
}

/// Collections over N live items of every kind and as much garbage in every
/// table, which each round after the first takes from the free lists.
#[cfg(target_os = "linux")]
#[test]
fn gc_mark_and_free_lists_scale_linearly() {
    let items = "(dotimes (i n)
        (setq items (cons (let ((x i)) (list x (vector x x) (make-string 8 ?x) (lambda () (setq x (1+ x))))) items)))";
    assert_forms_scale(&Spec::new("gc mark and free lists", 2500),
        &format!("(let ((items nil)) {items} (setq scaling--live items))"),
        &format!("(dotimes (_ 3) (let ((items nil)) {items}) (garbage-collect))"));
}

/// A collection's record costs the same however many the log already keeps:
/// 50 more at 41 and at 161 kept (after the helper's intervening collection),
/// under the 256 it stops at. Each is a minor
/// that dropped strings bring: a full's own work would hide the record's.
/// The budget sees each kept record copied or formatted again, not a bare
/// scan of them, which costs about an instruction each.
#[cfg(target_os = "linux")]
#[test]
fn collection_log_scales_constantly() {
    let minors = |n: &str| format!(
        "(let ((gc-cons-threshold 1000000000) (end (+ gcs-done {n})))
           (while (< gcs-done end) (make-string 31000 ?x)))");
    assert_forms_scale(&Spec::new("collection log", 40).budget(Budget::Slope { max_per_unit: 8.0, steps: 50 }),
        &format!("(progn (romacs--take-collections) {})", minors("n")), &minors("50"));
}
