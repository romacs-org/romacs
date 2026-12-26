//! lisp/completion/romacs-fzf.el's completion semantics against pinned GNU.  GNU has
//! no fzf style, so each case is answered there by GNU's own machinery:
//! a single fuzzy term by GNU's `flex' style, which matches the same
//! subsequences, and an extended query by its terms' meaning over the
//! candidates GNU's table lists past the boundary it reports, with GNU's
//! regexps and case folding.  Romacs answers every case through
//! `completion-all-completions' and `completion-try-completion' with
//! `completion-styles' set to (fzf), and the two must print the same:
//! the matches (as a set: GNU has no fzf ranking), the base size, and
//! the try-completion result. See crates/romacs-core/src/fzf/tests.rs for
//! fzf's own ranking tests. Here we check the metadata sort.
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;
include!("support/eval_printed.rs");

/// What only Romacs has: the metadata sort ranks as fzf does, lazily and
/// eagerly highlighted characters agree.
const ROMACS_ONLY: &str = r#"
(let* ((cands '("fuzzyfinder" "fuzzy-blurry-finder" "fuzzy-finder" "xff"))
       (md (list 'metadata '(category . test)))
       (completion-styles '(fzf))
       (all (completion-all-completions "ff" cands nil 2 md))
       (sorted (funcall (completion-metadata-get md 'display-sort-function) (oracle--strings all)))
       (faces (lambda (s) (let (fs) (dotimes (i (length s)) (push (and (get-text-property i 'face s) i) fs)) (delq nil (nreverse fs)))))
       (eager (let ((completion-lazy-hilit nil)) (oracle--strings (completion-all-completions "fb 'bar" '("foo/bar.el") nil 7))))
       (lazy (let ((completion-lazy-hilit t))
               (mapcar #'completion-lazy-hilit (oracle--strings (completion-all-completions "fb 'bar" '("foo/bar.el") nil 7)))))
       ;; With a sort of its own, the table's order breaks ties.
       (md2 (list 'metadata (cons 'display-sort-function (lambda (l) (sort l #'string>)))))
       (all2 (completion-all-completions "ab" '("xab" "zab" "yab") nil 2 md2))
       ;; File names: matched unquoted and by name, highlighted and
       ;; re-sorted the same way.
       (files (let* ((dir (file-name-as-directory (make-temp-file "fzf-only" t)))
                     (default-directory dir))
                (make-directory "sub") (make-directory "xsub") (write-region "" nil "a.txt")
                (prog1 (list (let ((completion-lazy-hilit nil))
                               (mapcar faces (oracle--strings (completion-all-completions "txt$$" #'read-file-name-internal nil 5))))
                             (let* ((md (list 'metadata (cons 'display-sort-function (lambda (l) (sort l #'string>)))))
                                    (all (completion-all-completions "sub$$" #'read-file-name-internal #'file-directory-p 5 md)))
                               (mapcar #'substring-no-properties
                                       (funcall (completion-metadata-get md 'display-sort-function) (oracle--strings all)))))
                  (delete-directory dir t)))))
  (list (mapcar #'substring-no-properties sorted)
        (mapcar faces eager) (mapcar faces lazy)
        (mapcar #'substring-no-properties
                (funcall (completion-metadata-get md2 'display-sort-function) (oracle--strings all2)))
        (oracle--strings (completion-all-completions "!x" '("b" "a" "x") nil 2 (list 'metadata)))
        files))
"#;

fn run_romacs(program: String) -> String {
    std::thread::Builder::new().stack_size(256 << 20).spawn(move || {
        let mut vm = gnu_lisp(&["lisp/completion/romacs-fzf.el"]);
        eval_printed(&mut vm, &program)
    }).unwrap().join().unwrap().unwrap()
}

#[test]
fn fzf_style_ranks_and_highlights() {
    let program = format!(
        "(progn (defun oracle--strings (r) (let (out) (while (consp r) (push (car r) out) (setq r (cdr r))) (nreverse out))) \
         (prin1-to-string {ROMACS_ONLY}))");
    let actual = run_romacs(program);
    assert_eq!(actual, concat!(
        r#"(("fuzzy-finder" "fuzzyfinder" "fuzzy-blurry-finder" "xff") "#,
        r#"((0 4 5 6)) ((0 4 5 6)) ("zab" "yab" "xab") ("b" "a") (((2 3 4)) ("sub/" "xsub/")))"#));
}

/// A folder's name is shown with its `$` doubled and a slash, and a name can
/// be written with its accent apart: the marks are on the letters shown, the
/// accent with its own.  ASCII folds by the buffer's own case table.
#[test]
fn accents_are_marked_where_they_are_shown_and_case_is_the_buffers() {
    let program = r#"
(prin1-to-string
 (let* ((marked (lambda (name shown query)
                  (let ((s (car (romacs--fzf-highlight (list shown) query 'smart 'face t (list name)))) at)
                    (dotimes (i (length s) (nreverse at)) (when (get-text-property i 'face s) (push i at))))))
        (table (copy-case-table (standard-case-table))))
   (set-case-syntax-pair ?Q ?z table)
   (list (funcall marked "$ω\u0301μος" "$$ω\u0301μος/" "ωμ")
         (funcall marked "Straße" "Straße" "strass")
         (romacs--fzf-filter '("Øre" "øre" "Ǿre" "O\u0338re") "Ore" 'smart nil)
         (with-temp-buffer (set-case-table table) (romacs--fzf-filter '("Q" "q" "ż") "z" 'smart nil)))))"#;
    assert_eq!(run_romacs(program.to_string()), concat!(
        r#"((2 3 4) (0 1 2 3 4) ("Øre" "Ǿre" "#, "\"O\u{338}re\"", r#") ("Q" "q" "ż"))"#));
}
