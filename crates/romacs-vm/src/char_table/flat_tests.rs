//! What reading a case table or a syntax table costs, and that every change
//! of a table's contents is read: a primitive that reads a character after
//! another descends no table's nodes for each.
use super::*;

fn vm() -> Vm {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm
}

/// SOURCE's printed value, and how many characters it read alone by
/// descending a table's nodes and how many rows it read, in a run after a
/// first (which makes what is made on first use).
fn counted(vm: &mut Vm, source: &str) -> (String, [usize; 2]) {
    let run = |vm: &mut Vm| {
        let before = reads();
        let value = vm.eval_source_raw(source).unwrap_or_else(|error| panic!("{source}: {error}"));
        let after = reads();
        (vm.display(value).unwrap(), [after[0] - before[0], after[1] - before[1]])
    };
    run(vm);
    run(vm)
}

/// SOURCE's printed value.
fn value(vm: &mut Vm, source: &str) -> String {
    let value = vm.eval_source_raw(source).unwrap_or_else(|error| panic!("{source}: {error}"));
    vm.display(value).unwrap()
}

/// SOURCE gives EXPECTED and reads no more than `STRAY` characters alone.
fn within(vm: &mut Vm, source: &str, expected: &str) {
    let (value, [alone, rows]) = counted(vm, source);
    assert_eq!(value, expected, "{source}");
    assert!(alone <= STRAY, "{source}: {alone} characters read alone by descending table nodes ({rows} rows read)");
}

/// The characters a run may read alone: a margin, since a run no other
/// thread disturbed reads none alone.
const STRAY: usize = 32;

#[test]
fn a_case_insensitive_compare_descends_no_table_per_character() {
    let mut vm = vm();
    within(&mut vm, "(let ((a (make-string 5000 ?a)) (b (make-string 5000 ?A)))
                      (list (compare-strings a nil nil b nil nil t) (compare-strings a nil nil b nil nil)
                            (compare-strings (concat a \"x\") nil nil (concat b \"Y\") nil nil t)
                            (compare-strings a 10 20 b 30 41 t)))",
           "(t 1 -5001 -11)");
    // Greek, Cyrillic and a raw byte: pages, read once each.
    within(&mut vm, "(let ((a (make-string 5000 ?α)) (b (make-string 5000 ?Α)) (c (make-string 5000 ?я)) (d (make-string 5000 ?Я)))
                      (list (compare-strings a nil nil b nil nil t) (compare-strings c nil nil d nil nil t)
                            (compare-strings (concat a \"\\377\") nil nil (concat b \"\\376\") nil nil t)))",
           "(t t 5001)");
    within(&mut vm, "(let ((keys nil)) (dotimes (i 500) (push (cons (format \"Key-%d\" i) i) keys))
                      (list (cdr (assoc-string \"KEY-7\" keys t)) (assoc-string \"KEY-7\" keys)))",
           "(7 nil)");
}

#[test]
fn case_conversion_descends_no_table_per_character() {
    let mut vm = vm();
    within(&mut vm, "(let ((s (concat (make-string 3000 ?a) (make-string 3000 ?Ω) \"ǅß\")))
                      (list (length (upcase s)) (substring (upcase s) -4) (substring (downcase (upcase s)) 2998 3002)
                            (substring (downcase (upcase s)) -4)))",
           "(6003 \"ΩǄSS\" \"aaωω\" \"ωǆss\")");
    within(&mut vm, "(let ((n 0)) (dotimes (i 5000) (setq n (+ n (upcase ?a) (downcase ?Ω)))) n)", "5170000");
}

#[test]
fn a_syntax_skip_descends_no_table_per_call() {
    let mut vm = vm();
    within(&mut vm, "(with-temp-buffer
                      (dotimes (_ 2000) (insert \"word next_one, \"))
                      (goto-char (point-min))
                      (let ((n 0)) (while (not (eobp)) (skip-syntax-forward \"^w_\") (skip-syntax-forward \"w_\") (setq n (1+ n))) n))",
           "4001");
    within(&mut vm, "(let ((n 0)) (dotimes (i 5000) (setq n (+ n (char-syntax ?a) (char-syntax ?\\()))) n)", "795000");
}

#[test]
fn a_syntax_scan_descends_no_table_per_call() {
    let mut vm = vm();
    within(&mut vm, "(with-temp-buffer
                      (dotimes (_ 2000) (insert \"(a b) \"))
                      (goto-char (point-min))
                      (let ((n 0)) (while (scan-sexps (point) 1) (goto-char (scan-sexps (point) 1)) (setq n (1+ n))) n))",
           "2000");
}

/// A table made for one use costs its row, not a descent for each character
/// read under it, and no other table's rows are read again for it.
#[test]
fn a_fresh_table_costs_its_row() {
    let mut vm = vm();
    let (value, [alone, rows]) = counted(&mut vm, "(with-temp-buffer
          (insert \"word and_more words\")
          (let ((n 0))
            (dotimes (_ 200)
              (let ((s (make-char-table 'syntax-table)))
                (set-char-table-parent s (standard-syntax-table))
                (aset s ?_ '(2))
                (set-syntax-table s)
                (goto-char 6)
                (setq n (+ n (skip-syntax-forward \"w\")))))
            n))");
    assert_eq!(value, "1600");
    // Each table's row and its parent's.
    assert!(alone <= STRAY && rows <= 200 * 8, "{alone} characters read alone and {rows} rows read for 200 fresh tables");
}

#[test]
fn a_write_to_a_table_or_its_parent_is_read() {
    let mut vm = vm();
    assert_eq!(value(&mut vm, "(with-temp-buffer
          (insert \"a.b-c\")
          (let ((parent (make-char-table 'syntax-table)) (s (make-char-table 'syntax-table)) (out nil)
                (skip (lambda () (goto-char 1) (skip-syntax-forward \"w\"))))
            (set-char-table-parent parent (standard-syntax-table))
            (set-char-table-parent s parent)
            (set-syntax-table s)
            (push (funcall skip) out)
            (aset s ?. '(2))
            (push (funcall skip) out)
            (aset parent ?- '(2))
            (push (funcall skip) out)
            (push (char-syntax ?-) out)
            (aset s ?- '(1))
            (push (funcall skip) out)
            (set-char-table-parent s (standard-syntax-table))
            (aset s ?- nil)
            (push (list (funcall skip) (char-syntax ?-) (string-match \"\\\\w+\" \"a.b-c\") (match-end 0)) out)
            (set-syntax-table (standard-syntax-table))
            (push (funcall skip) out)
            (nreverse out)))"), "(1 3 5 119 3 (3 95 0 3) 1)");
}

/// A descriptor is a cons a program may alter without writing the table
/// that holds it, and the next read sees it, as GNU's does.
#[test]
fn a_descriptor_altered_in_place_is_read() {
    let mut vm = vm();
    assert_eq!(value(&mut vm, "(with-temp-buffer
          (insert \"a.b\")
          (let ((s (make-char-table 'syntax-table)) (entry (list 1)) (out nil))
            (set-char-table-parent s (standard-syntax-table))
            (aset s ?. entry)
            (set-syntax-table s)
            (goto-char 1)
            (push (list (skip-syntax-forward \"w\") (char-syntax ?.) (string-match \"\\\\w+\" \"a.b\") (match-end 0)) out)
            (setcar entry 2)
            (goto-char 1)
            (push (list (skip-syntax-forward \"w\") (char-syntax ?.) (string-match \"\\\\w+\" \"a.b\") (match-end 0)) out)
            (push (scan-sexps 1 1) out)
            (setcar entry 1)
            (push (scan-sexps 1 1) out)
            (nreverse out)))"), "((1 46 0 1) (3 119 0 3) 4 2)");
}

#[test]
fn a_case_table_set_or_written_is_read() {
    let mut vm = vm();
    assert_eq!(value(&mut vm, "(let ((out nil) (fold (lambda (a b) (compare-strings a nil nil b nil nil t))))
          (with-temp-buffer
            (let ((d (make-char-table 'case-table)))
              (aset d ?A ?a)
              (push (list (funcall fold \"q\" \"Q\") (upcase \"aq\")) out)
              (set-case-table d)
              (push (list (funcall fold \"a\" \"A\") (funcall fold \"q\" \"Q\") (upcase \"aq\") (downcase \"AQ\")) out)
              (aset (char-table-extra-slot d 0) ?q ?Q)
              (push (list (funcall fold \"q\" \"Q\") (upcase \"aq\")) out)
              (aset d ?Q ?q)
              (push (downcase \"AQ\") out)
              ;; Another buffer keeps the standard table.
              (with-temp-buffer (push (list (funcall fold \"z\" \"Z\") (upcase \"z\")) out))
              (push (funcall fold \"z\" \"Z\") out)))
          (push (funcall fold \"z\" \"Z\") out)
          (nreverse out))"), "((t \"AQ\") (t 1 \"Aq\" \"aQ\") (t \"AQ\") \"aq\" (t \"Z\") 1 t)");
}

#[test]
fn a_unibyte_buffer_folds_bytes_as_bytes() {
    let mut vm = vm();
    assert_eq!(value(&mut vm, "(let ((fold (lambda (a b) (compare-strings a nil nil b nil nil t))))
          (list (funcall fold \"é\" \"É\") (funcall fold \"\\351\" \"\\311\") (funcall fold \"a\\351\" \"A\\351\")
                (with-temp-buffer (set-buffer-multibyte nil)
                  (list (funcall fold \"é\" \"É\") (funcall fold \"\\351\" \"\\311\") (funcall fold \"a\\351\" \"A\\351\")
                        (funcall fold \"λ\" \"Λ\") (upcase \"a\\351\") (upcase ?\\351) (upcase ?a)))))"),
        "(t 1 t (1 1 t t #u8(65 233) 233 65))");
}

/// `own-cases` installs a copy of the standard case table in the current
/// buffer and gives its downcase and upcase tables. `folds` gives `upcase` and
/// `downcase` of texts of C repeated, as the character they repeat, and where
/// the folding comparison with WITH repeated parts, or the error each
/// signals: of ASCII, unibyte and with a Greek letter first, at lengths on
/// each side of a piece, as one answer where all of them agree.
const FOLDS: &str = "(progn
  (fset 'own-cases (lambda () (let* ((d (copy-sequence (standard-case-table))) (u (copy-sequence (char-table-extra-slot d 0))))
    (set-char-table-extra-slot d 0 u) (set-char-table-extra-slot d 1 nil) (set-char-table-extra-slot d 2 nil) (set-case-table d) (cons d u))))
  (fset 'same-char (lambda (s) (let ((c (aref s (1- (length s))))) (if (string-match (concat \"\\\\`[αΑ]?\" (regexp-quote (char-to-string c)) \"+\\\\'\") s) c s))))
  (fset 'folds (lambda (c with) (let ((case-fold-search nil) seen)
    (dolist (n '(1 2 64 65 130 300))
      (dolist (s (list (make-string n c t) (make-string n c) (concat \"α\" (make-string n c t))))
        (let* ((other (if (multibyte-string-p s) (make-string n with t) (make-string n with)))
               (b (if (= (length s) n) other (concat \"α\" other)))
               (got (list (condition-case e (same-char (upcase s)) (error (car e))) (condition-case e (same-char (downcase s)) (error (car e)))
                          (condition-case e (compare-strings s nil nil b nil nil t) (error (car e))))))
          (when (numberp (nth 2 got)) (setcar (nthcdr 2 got) (- (abs (nth 2 got)) (- (length s) n))))
          (unless (member got seen) (push got seen)))))
    (if (cdr seen) (nreverse seen) (car seen))))))";

fn folds() -> Vm {
    let mut vm = vm();
    vm.eval_source_raw(FOLDS).unwrap();
    vm
}

/// A table written, given another parent, or set for one call is read by the
/// next call, whatever the last one read and however long its text.
#[test]
fn a_fold_never_answers_from_a_table_as_it_was() {
    let mut vm = folds();
    assert_eq!(value(&mut vm, "(with-temp-buffer
          (let* ((own (own-cases)) (d (car own)) (u (cdr own)) (p (make-char-table 'case-table)) out)
            (push (folds ?q ?Q) out)
            (aset u ?q ?x) (aset d ?q ?y)
            (push (folds ?q ?Q) out)
            (push (progn (set-case-table (standard-case-table)) (prog1 (folds ?q ?Q) (set-case-table d))) out)
            (push (folds ?q ?Q) out)
            (aset u ?q nil) (aset d ?q nil) (aset p ?q ?5)
            (push (folds ?q ?Q) out)
            (set-char-table-parent u p) (set-char-table-parent d p)
            (push (folds ?q ?5) out)
            (aset p ?q ?6)
            (push (folds ?q ?5) out)
            (garbage-collect)
            (push (folds ?q ?6) out)
            (nreverse out)))"),
        "((81 113 t) (120 121 1) (81 113 t) (120 121 1) (113 113 1) (53 53 t) (54 54 1) (54 54 t))");
}

/// An ASCII letter the table takes outside ASCII becomes that character in
/// multibyte text, one of Latin-1 included; in unibyte text, where it is no
/// byte, it keeps its ordinary ASCII casing in the direction asked for.
#[test]
fn an_ascii_letter_cased_outside_ascii_is_no_byte() {
    let mut vm = folds();
    assert_eq!(value(&mut vm, "(with-temp-buffer
          (let* ((own (own-cases)) (d (car own)) (u (cdr own)) (long (make-string 90 ?a)) out)
            (aset u ?i ?İ) (aset d ?I ?ı) (aset u ?e ?É) (aset d ?E ?é) (aset u ?ı ?I)
            (dolist (s (list \"hie\" (string-to-multibyte \"hie\") \"hieΛ\" \"ı\")) (push (upcase s) out))
            (dolist (s (list \"HIE\" (string-to-multibyte \"HIE\") \"HIEλ\" \"İ\")) (push (downcase s) out))
            (push (substring (upcase (concat (string-to-multibyte long) \"i\" long)) 88 93) out)
            (push (substring (upcase (concat long \"i\" long)) 88 93) out)
            (push (list (compare-strings \"hi\" nil nil \"Hİ\" nil nil t) (compare-strings \"ıi\" nil nil \"Ii\" nil nil t) (compare-strings \"hi\" nil nil \"HI\" nil nil t)
                        (compare-strings \"ae\" nil nil \"AE\" nil nil t) (compare-strings \"ae\" nil nil \"AÉ\" nil nil t)) out)
            (mapconcat (lambda (x) (if (stringp x) (concat (if (multibyte-string-p x) \"m:\" \"u:\") x) (format \"%S\" x))) (nreverse out) \" \")))"),
        "\"u:HIE m:HİÉ m:HİÉΛ m:I u:hie m:hıé m:hıéλ m:i̇ m:AAİAA u:AAIAA (t t 2 2 t)\"");
}

/// An entry that is no character signals when a text reaches its letter and
/// not before, a pair of equal letters never; one that is no natural number
/// is the letter itself.
#[test]
fn a_malformed_entry_signals_only_where_it_is_reached() {
    let mut vm = folds();
    assert_eq!(value(&mut vm, "(with-temp-buffer
          (let* ((own (own-cases)) (d (car own)) (u (cdr own)) out)
            (aset u ?q (1+ (max-char))) (aset d ?q 'none) (aset u ?r -5) (aset d ?r \"r\")
            (push (folds ?q ?Q) out) (push (folds ?q ?q) out) (push (folds ?r ?R) out) (push (folds ?a ?A) out)
            (let ((a (make-string 100 ?a)))
              (dolist (s (list (concat a \"q\") (string-to-multibyte (concat a \"q\")) (concat a \"λq\")))
                (push (condition-case e (upcase s) (error e)) out))
              (push (list (compare-strings (concat a \"xq\") nil nil (concat (upcase a) \"yQ\") nil nil t)
                          (compare-strings (concat a \"xq\") nil 101 (concat (upcase a) \"XQ\") nil 101 t)
                          (condition-case e (compare-strings (concat a \"xq\") nil nil (concat (upcase a) \"XQ\") nil nil t) (error e))) out))
            (nreverse out)))"),
        "((wrong-type-argument 113 wrong-type-argument) (wrong-type-argument 113 t) (114 114 1) (65 97 t) \
         (wrong-type-argument characterp 4194304) (wrong-type-argument characterp 4194304) (wrong-type-argument characterp 4194304) \
         (-101 t (wrong-type-argument characterp 4194304)))");
}

/// The position a folding comparison gives is that of the character that
/// decides, wherever it is and wherever a letter outside ASCII is.
#[test]
fn a_folding_comparison_gives_the_position_that_decides() {
    let mut vm = vm();
    assert_eq!(value(&mut vm, "(let (wrong)
          (dolist (n '(1 2 63 64 65 66 130))
            (dolist (greek (list nil 0 (/ n 2) (1- n)))
              (let ((a (make-string n ?a t)) (b (make-string n ?A t)))
                (when greek (aset a greek ?λ) (aset b greek ?Λ))
                (unless (eq (compare-strings a nil nil b nil nil t) t) (push (list n greek) wrong))
                (dotimes (i n)
                  (let ((c (copy-sequence b)))
                    (aset c i ?z)
                    (unless (and (eql (abs (compare-strings a nil nil c nil nil t)) (1+ i)) (eq (compare-strings a nil i c nil i t) t)
                                 (eq (compare-strings a (1+ i) nil c (1+ i) nil t) t))
                      (push (list n greek i) wrong))))
                (unless (and (eql (compare-strings a nil nil (concat b \"a\") nil nil t) (- (1+ n))) (eql (compare-strings (concat a \"a\") nil nil b nil nil t) (1+ n)))
                  (push (list n greek 'end) wrong)))))
          wrong)"), "nil");
}

/// A byte above ASCII a table maps to another is cased in unibyte text of
/// any length, its neighbours that have no entry left alone.
#[test]
fn a_byte_above_ascii_the_table_maps_is_cased() {
    let mut vm = folds();
    assert_eq!(value(&mut vm, "(with-temp-buffer
          (let* ((own (own-cases)) (raw (lambda (b) (unibyte-char-to-multibyte b))) (s (apply 'concat (make-list 100 (unibyte-string 97 233 234)))) out)
            (push (equal (upcase s) (apply 'concat (make-list 100 (unibyte-string 65 233 234)))) out)
            (aset (cdr own) (funcall raw 233) (funcall raw 201))
            (push (equal (upcase s) (apply 'concat (make-list 100 (unibyte-string 65 201 234)))) out)
            (aset (cdr own) (funcall raw 233) ?é)
            (push (equal (upcase s) (apply 'concat (make-list 100 (unibyte-string 65 233 234)))) out)
            (aset (cdr own) (funcall raw 233) nil)
            (push (equal (upcase s) (apply 'concat (make-list 100 (unibyte-string 65 233 234)))) out)
            (nreverse out)))"), "(t t t t)");
}

/// In a unibyte buffer a character below 256 folds as a byte, whatever
/// character the table gives for it; in a multibyte one as that character.
#[test]
fn a_unibyte_buffer_folds_no_byte_to_a_character() {
    let mut vm = folds();
    assert_eq!(value(&mut vm, "(with-temp-buffer
          (let* ((own (own-cases)) (fold (lambda (a b) (compare-strings a nil nil b nil nil t))) out)
            (aset (cdr own) ?é ?É) (aset (cdr own) ?É ?É) (aset (cdr own) ?i ?İ) (aset (cdr own) ?λ ?Λ) (aset (cdr own) ?Λ ?Λ)
            (dolist (multibyte '(t nil))
              (set-buffer-multibyte multibyte)
              (push (list (funcall fold \"é\" \"É\") (funcall fold \"i\" \"I\") (funcall fold \"ai\" \"Aİ\") (funcall fold \"λ\" \"Λ\")
                          (and (assoc-string \"é\" '(\"É\") t) t) (and (assoc-string \"i\" '(\"I\") t) t)) out))
            (nreverse out)))"), "((t 1 t t t nil) (1 t -2 t nil t))");
}
