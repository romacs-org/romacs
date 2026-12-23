//! The text-property writers (textprop.c `add_text_properties_1`,
//! `set_text_properties`, `Fremove_text_properties`,
//! `Fremove_list_of_text_properties`) must answer as pinned GNU does: their
//! return values, the buffer's modified state and counts, its undo records,
//! its hooks and its read-only refusals, over text whose runs already have
//! the properties, have others, or have them in part.
//!
//! GNU leaves intervals unmerged, which `object-intervals` and the undo
//! records of a later change show; a row reads each character's properties
//! and records undo on text whose intervals are its runs.
#[path = "support/gnu_rows.rs"]
mod gnu_rows;
use romacs_vm::Vm;

/// Each character's properties of the current buffer or of a string.
const PLISTS: &str = "(defun tpw-plists (&optional object)
    (let ((n (if (stringp object) (length object) (buffer-size))) (first (if (stringp object) 0 1)) (out nil))
      (dotimes (i n) (push (text-properties-at (+ first i) object) out))
      (nreverse out)))";

/// One GNU session reads them all: a row's symbols are its own.
const ROWS: &[&str] = &[
    // What each writer returns, a buffer's runs having the property, another or none.
    r#"(with-temp-buffer (insert "abcdefghij")
        (list (put-text-property 1 4 'face 'bold)
              (add-text-properties 1 4 '(face bold))
              (add-text-properties 1 6 '(face bold))
              (add-text-properties 2 3 '(face italic))
              (add-text-properties 1 6 '(face bold x 1))
              (add-text-properties 1 6 '(x 1 face bold))
              (add-text-properties 3 5 '(x 1 y 2))
              (add-text-properties 1 1 '(z 1))
              (add-text-properties 4 2 '(z 1))
              (remove-text-properties 7 9 '(face nil))
              (remove-text-properties 3 9 '(face nil))
              (remove-text-properties 1 11 '(q nil r nil))
              (remove-list-of-text-properties 1 11 '(q r))
              (remove-list-of-text-properties 1 11 '(q y))
              (remove-list-of-text-properties 1 11 nil)
              (remove-text-properties 1 11 nil)
              (tpw-plists)))"#,
    r#"(with-temp-buffer (insert "abcdefghij")
        (list (set-text-properties 1 4 nil)
              (set-text-properties 1 4 '(a 1 b 2))
              (set-text-properties 1 4 '(a 1 b 2))
              (set-text-properties 2 6 '(b 3))
              (set-text-properties 5 5 '(c 3))
              (set-text-properties 8 10 nil)
              (set-text-properties 1 3 nil)
              (tpw-plists)))"#,
    // The same of a string, then of characters of several bytes.
    r#"(let ((s (copy-sequence "abcdefghij")))
        (list (put-text-property 0 3 'face 'bold s)
              (add-text-properties 0 3 '(face bold) s)
              (add-text-properties 0 5 '(face bold) s)
              (add-text-properties 1 2 '(face italic x 1) s)
              (remove-text-properties 6 8 '(face nil) s)
              (remove-text-properties 2 8 '(face nil) s)
              (remove-list-of-text-properties 0 10 '(q r) s)
              (remove-list-of-text-properties 0 10 '(q x) s)
              (set-text-properties 0 2 '(a 1) s)
              (set-text-properties 0 2 '(a 1) s)
              (set-text-properties 4 6 nil s)
              (tpw-plists s)
              (set-text-properties 0 10 nil s)
              (object-intervals s)
              (set-text-properties 0 10 nil s)))"#,
    r#"(let ((s (copy-sequence "aλ🙂zλb")))
        (list (add-text-properties 1 3 '(p 1) s) (add-text-properties 2 5 '(p 1) s) (add-text-properties 1 5 '(p 1) s)
              (remove-text-properties 3 4 '(p nil) s) (tpw-plists s)
              (with-temp-buffer (insert s)
                (list (add-text-properties 2 4 '(q 2)) (remove-text-properties 1 3 '(p nil q nil)) (tpw-plists)))))"#,
    // A unibyte buffer takes the same writes, and keeps each plist newest first.
    r#"(with-temp-buffer (set-buffer-multibyte nil) (insert "abcdef")
        (list (put-text-property 1 3 'face 'bold) (add-text-properties 1 3 '(face bold)) (add-text-properties 2 5 '(face bold))
              (remove-text-properties 4 6 '(face nil)) (get-text-property 2 'face) (get-text-property 4 'face)
              (next-single-property-change 1 'face) (set-text-properties 1 2 nil) (get-text-property 1 'face)
              (buffer-modified-p) (tpw-plists)))"#,
    r#"(with-temp-buffer (set-buffer-multibyte nil) (insert "abcd")
        (put-text-property 1 3 'zz 1) (put-text-property 1 3 'aa 2) (put-text-property 1 2 'zz 5)
        (set-text-properties 3 4 '(m 1 b 2 z 3))
        (goto-char 3) (insert-and-inherit (propertize "x" 'n 1 'zz 7))
        (list (tpw-plists) (tpw-plists (buffer-substring 1 5))
              (progn (set-buffer-multibyte t) (tpw-plists))))"#,
    // A write that changes no run leaves the buffer unmodified and its counts alone;
    // any other advances the modification count and not the character count.
    r#"(with-temp-buffer (insert "abcdefghij") (set-buffer-modified-p nil)
        (let ((log nil) (m (buffer-modified-tick)) (c (buffer-chars-modified-tick)))
          (dolist (f (list (lambda () (put-text-property 1 4 'face 'bold))
                           (lambda () (put-text-property 1 4 'face 'bold))
                           (lambda () (add-text-properties 2 3 '(face bold)))
                           (lambda () (remove-text-properties 5 9 '(face nil)))
                           (lambda () (remove-text-properties 2 9 '(face nil)))
                           (lambda () (set-text-properties 6 8 nil))
                           (lambda () (set-text-properties 1 2 nil))
                           (lambda () (remove-list-of-text-properties 1 11 '(face)))
                           (lambda () (remove-list-of-text-properties 1 11 '(face)))))
            (set-buffer-modified-p nil)
            (funcall f)
            (push (list (buffer-modified-p) (- (buffer-modified-tick) m) (- (buffer-chars-modified-tick) c)) log)
            (setq m (buffer-modified-tick) c (buffer-chars-modified-tick)))
          (nreverse log)))"#,
    // Undo names each interval a change touched and its old value, in GNU's order.
    r#"(mapcar (lambda (change)
          (with-temp-buffer (insert "abcdefghij") (put-text-property 3 6 'face 'bold) (put-text-property 5 9 'x 1)
            (buffer-enable-undo) (set-buffer-modified-p nil) (setq buffer-undo-list nil)
            (list (funcall change) buffer-undo-list (buffer-modified-p))))
        (list (lambda () (add-text-properties 2 10 '(face bold x 2)))
              (lambda () (add-text-properties 3 6 '(face bold)))
              (lambda () (put-text-property 4 7 'face 'bold))
              (lambda () (put-text-property 1 11 'q nil))
              (lambda () (remove-text-properties 4 8 '(face nil q nil)))
              (lambda () (remove-text-properties 1 3 '(face nil)))
              (lambda () (remove-list-of-text-properties 1 11 '(x q)))
              (lambda () (set-text-properties 3 9 '(q 1 x 2)))
              (lambda () (set-text-properties 5 6 nil))
              (lambda () (set-text-properties 1 3 nil))
              (lambda () (add-face-text-property 2 7 'italic))
              (lambda () (let ((buffer-undo-list t)) (put-text-property 1 11 'face 'italic)))))"#,
    // Read-only text and buffers, and what lifts them.
    r#"(with-temp-buffer (insert "abcdefg") (put-text-property 2 4 'read-only t)
        (list (condition-case e (put-text-property 1 3 'face 'bold) (error e))
              (condition-case e (put-text-property 4 6 'face 'bold) (error e))
              (condition-case e (remove-text-properties 3 4 '(read-only nil)) (error e))
              (let ((inhibit-read-only t)) (put-text-property 1 3 'face 'bold))
              (let ((inhibit-read-only '(t))) (condition-case e (put-text-property 1 3 'x 1) (error e)))
              (let ((inhibit-read-only '(u))) (condition-case e (put-text-property 1 3 'y 1) (error e)))
              (let ((buffer-read-only t)) (condition-case e (put-text-property 4 6 'x 1) (error (car e))))
              (let ((buffer-read-only t)) (condition-case e (put-text-property 4 6 'face 'bold) (error (car e))))
              (let ((buffer-read-only t) (inhibit-read-only t)) (put-text-property 4 6 'x 1))
              (let ((default-text-properties '(read-only dflt))) (condition-case e (put-text-property 5 6 'z 1) (error e)))
              (let ((char-property-alias-alist '((read-only ro))))
                (put-text-property 6 7 'ro 'aliased) (condition-case e (put-text-property 6 7 'z 1) (error e)))
              (progn (put 'tpw-ro 'read-only 'by-category) (put-text-property 7 8 'category 'tpw-ro)
                (condition-case e (put-text-property 7 8 'z 1) (error e)))
              (tpw-plists)))"#,
    // Change hooks bracket a write that changes a run. Inhibited, they and
    // `deactivate-mark' stay quiet, as `with-silent-modifications' relies on.
    r#"(with-temp-buffer (insert "abcdef") (set-buffer-modified-p nil)
        (let* ((log nil)
               (before-change-functions (list (lambda (b e) (push (list 'b b e) log))))
               (after-change-functions (list (lambda (b e l) (push (list 'a b e l) log)))))
          (put-text-property 2 5 'face 'bold) (put-text-property 2 5 'face 'bold)
          (add-text-properties 1 3 '(face bold))
          (remove-text-properties 1 7 '(nope nil))
          (set-text-properties 5 7 nil)
          (remove-list-of-text-properties 1 3 '(face))
          (let ((inhibit-modification-hooks t)) (put-text-property 1 3 'x 1))
          (setq deactivate-mark nil)
          (let ((m (buffer-modified-p)) (inhibit-modification-hooks t) (buffer-undo-list t))
            (put-text-property 1 6 'y 2) (restore-buffer-modified-p m))
          (list (nreverse log) (buffer-modified-p) deactivate-mark (tpw-plists))))"#,
    r#"(with-temp-buffer (insert "abcdef")
        (let ((log nil))
          (put-text-property 2 4 'modification-hooks (list (lambda (b e) (push (list b e) log))))
          (put-text-property 1 6 'face 'bold) (put-text-property 5 6 'x 1)
          (let ((inhibit-modification-hooks t)) (put-text-property 1 6 'face 'italic))
          (list (nreverse log) (get-text-property 3 'face))))"#,
    // Runs with equal properties in other orders keep their own (romacs#162).
    r#"(with-temp-buffer (insert "abcdef") (put-text-property 2 4 'face 'bold) (put-text-property 3 5 'k 1)
        (put-text-property 2 4 'rear-nonsticky '(face))
        (goto-char 4) (insert-and-inherit "X") (goto-char 2) (insert-and-inherit "Y")
        (tpw-plists))"#,
    r#"(with-temp-buffer (insert (propertize "b" 'a 1 'b 2)) (goto-char 1)
        (insert-and-inherit (propertize "x" 'a 1 'b 2)) (tpw-plists))"#,
    r#"(with-temp-buffer (insert "abcd") (set-text-properties 1 3 '(p 1 q 2)) (set-text-properties 3 5 '(q 2 p 3))
        (put-text-property 2 3 'p 3) (list (tpw-plists) (next-property-change 1) (next-property-change 2)))"#,
    r#"(with-temp-buffer (let ((s (propertize "ab" 'p 1 'q 2 'rear-nonsticky t))) (insert s) (insert-and-inherit s))
        (list (tpw-plists) (next-property-change 1) (previous-property-change 5)))"#,
    r#"(with-temp-buffer (insert (propertize "a" 'p 1 'q 2)) (insert (propertize "b" 'q 2 'p 1))
        (put-text-property 1 2 'p 1) (put-text-property 1 3 'q 2) (list (tpw-plists) (next-property-change 1)))"#,
    r#"(let ((s (copy-sequence "ab"))) (set-text-properties 0 1 '(p 1 q 2) s) (set-text-properties 1 2 '(q 2 p 1) s)
        (list (tpw-plists s) (next-property-change 0 s) (equal-including-properties s (propertize "ab" 'p 1 'q 2))
              (with-temp-buffer (insert s) (tpw-plists))))"#,
    // A syntax-table property reaches the scanner whichever writer wrote it: `q' is a
    // word character unless the property makes it a string quote.
    r#"(with-temp-buffer (insert "q bc q x") (setq syntax-propertize--done most-positive-fixnum)
        (let ((parse-sexp-lookup-properties t) (delimiter (string-to-syntax "\"")))
          (list (scan-sexps 1 1)
                (progn (put-text-property 1 2 'syntax-table delimiter) (put-text-property 6 7 'syntax-table delimiter) (scan-sexps 1 1))
                (progn (remove-text-properties 6 7 '(syntax-table nil)) (condition-case e (scan-sexps 1 1) (error (car e))))
                (progn (set-text-properties 6 7 (list 'syntax-table delimiter)) (scan-sexps 1 1))
                (progn (set-text-properties 1 9 nil) (scan-sexps 1 1)))))"#,
    // More changes than are logged apart (64), the last ones far before the first.
    r#"(with-temp-buffer (dotimes (_ 80) (insert "(" (make-string 299 ?x))) (setq syntax-propertize--done most-positive-fixnum)
        (let ((parse-sexp-lookup-properties t))
          (list (car (parse-partial-sexp 1 24001))
                (progn (dotimes (i 79) (let ((at (1+ (* 300 (- 79 i))))) (put-text-property at (1+ at) 'syntax-table (string-to-syntax ".")))) (car (parse-partial-sexp 1 24001))))))"#,
    // Walks and a face write over more runs than one stretch between polls takes (1,024 and 4,096).
    r#"(with-temp-buffer (dotimes (i 5000) (insert (propertize "a" 'category (if (= (% i 2) 0) 'tpw-even 'tpw-odd)))) (put-text-property 5000 5001 'far 1) (put-text-property 1 2 'near 2)
        (list (next-single-property-change 1 'far) (next-single-char-property-change 1 'far) (previous-single-property-change 5000 'near)
              (previous-single-char-property-change 5000 'near) (text-property-any 1 5001 'far 1) (add-face-text-property 1 5001 'bold)
              (mapcar #'text-properties-at '(1 1025 4096 4097 5000))))"#,
    r#"(with-temp-buffer (insert "abcdef") (put-text-property 2 4 'face 'bold)
        (list (add-face-text-property 1 5 'italic) (add-face-text-property 3 6 'underline t)
              (add-face-text-property 1 2 'italic) (tpw-plists)))"#,
    // Reading: a property, its category's, an alias's, the default, and past the ends.
    r#"(progn (put 'tpw-cat 'face 'cat-face)
        (with-temp-buffer (insert "abcdef") (put-text-property 1 3 'category 'tpw-cat)
          (put-text-property 2 5 'alt 'alt-face) (put-text-property 5 6 'face nil)
          (let ((char-property-alias-alist '((face alt other))) (default-text-properties '(face dflt q 7)))
            (list (mapcar (lambda (p) (get-text-property p 'face)) '(1 2 3 4 5 6 7))
                  (mapcar (lambda (p) (get-text-property p 'q)) '(1 6))
                  (get-text-property 1 'nope)
                  (condition-case e (get-text-property 8 'face) (error e))
                  (condition-case e (get-text-property 0 'face) (error e))))))"#,
    // A key is its symbol, by `eq'; no text has a property under anything else.
    r#"(let* ((u (make-symbol "face")) (s (propertize "abc" u 1 'face 2)))
        (list (get-text-property 0 u s) (get-text-property 0 'face s) (length (text-properties-at 0 s))
              (eq (car (memq u (text-properties-at 0 s))) u)
              (remove-text-properties 0 3 (list u nil) s) (get-text-property 0 u s) (get-text-property 0 'face s)
              (with-temp-buffer (insert "abc")
                (list (add-text-properties 1 3 (list u 5 'face 6)) (add-text-properties 1 3 (list u 5))
                      (get-text-property 1 u) (get-text-property 1 'face) (next-single-property-change 1 u)
                      (remove-list-of-text-properties 1 4 (list u)) (get-text-property 1 u) (get-text-property 1 'face)))))"#,
    r#"(with-temp-buffer (insert "abc") (put-text-property 1 3 'face 'bold)
        (list (get-text-property 1 7) (get-text-property 1 "s") (get-text-property 0 '(a) (propertize "x" 'face 'bold))
              (let ((default-text-properties '(7 seven))) (get-text-property 1 7))))"#,
    // The plist is checked before the range, and the range before the object's text.
    r#"(list (add-text-properties 'bad 'bad nil 15) (condition-case e (add-text-properties 0 0 '(p 1) 15) (error e))
        (condition-case e (add-text-properties 'bad (expt 2 63) '(p 1) "abc") (error e))
        (condition-case e (add-text-properties (expt 2 63) (make-marker) '(p 1) "abc") (error e)))"#,
    // A bignum position is the nearest fixnum, and an error names the caller's own.
    r#"(with-temp-buffer (insert "abc") (let ((big (expt 2 63)) (out nil))
        (dolist (object (list "abc" nil))
          (dolist (r (list (cons big big) (cons 0 big) (cons big 0) (cons big (1+ big)) (cons big (- big)) (cons (- big) (- big))
                           (cons 0 (- big)) (cons (- big) (- -1 big)) (cons big most-positive-fixnum)))
            (push (condition-case e (add-text-properties (car r) (cdr r) '(p 1) object) (error e)) out)))
        (nreverse out)))"#,
    r#"(with-temp-buffer (insert "abc") (let ((m (copy-marker 1)) (end (expt 2 63)))
        (condition-case e (add-text-properties m end '(p 1)) (error (list (car e) (eq (car (cdr e)) m) (eq (nth 2 e) end))))))"#,
    // Markers and narrowing; a key given twice; a value is itself, not its equal.
    r#"(with-temp-buffer (insert "abcd") (narrow-to-region 2 4) (let ((s (copy-sequence "xyz")))
        (list (add-text-properties (copy-marker 2) (copy-marker 3) '(p 1) s) (tpw-plists s) (point)
              (condition-case e (add-text-properties 1 3 '(p 7)) (error e)) (condition-case e (add-text-properties 3 5 '(p 6)) (error e))
              (text-properties-at 3) (add-text-properties (copy-marker 2) 4 '(p 7))
              (text-properties-at 2) (text-properties-at 3))))"#,
    r#"(let ((s (copy-sequence "λ🙂z"))) (list (add-text-properties 0 2 '(p nil q 2) s) (add-text-properties 0 2 '(p nil q 2) s)
        (add-text-properties 1 3 '(p 1 p 2) s) (add-text-properties 1 3 '(p 1 p 2) s) (tpw-plists s)))"#,
    r#"(let ((s (string-as-multibyte "abc")) (v (vector 1)) (w (vector 1))) (list (add-text-properties 0 3 (list 'p v) s)
        (add-text-properties 0 3 (list 'p v) s) (add-text-properties 0 3 (list 'p w) s) (eq w (get-text-property 1 'p s))))"#,
    // Another buffer, one that is read-only, and a killed one.
    r#"(let ((origin (current-buffer)) (target (get-buffer-create "tpw-target"))) (with-current-buffer target (insert "λ🙂z"))
        (list (add-text-properties 1 3 '(p 7 q 8) target) (with-current-buffer target (setq buffer-read-only t) (list (tpw-plists) (point)))
              (condition-case e (add-text-properties 1 4 '(p 8) target) (error (list (car e) (eq (car (cdr e)) target)))) (eq origin (current-buffer))
              (with-current-buffer target (tpw-plists))
              (progn (kill-buffer target) (kill-buffer (setq target (get-buffer-create "tpw-empty"))) (add-text-properties 99 99 '(p 1) target))
              (condition-case e (add-text-properties 1 1 nil target) (error e))
              (condition-case e (add-text-properties 1 2 '(p 1) target) (error e))
              (condition-case e (add-text-properties 1 1 '(p 1 bad) target) (error e)) (eq origin (current-buffer))))"#,
    // A category may be nil or t, or no symbol; the text's own nil hides its value.
    r#"(mapcar (lambda (c) (unwind-protect (with-temp-buffer (insert "abc") (add-text-properties 1 4 (list 'category c)) (put c 'read-only 'locked)
        (list (condition-case e (add-text-properties 1 4 '(p 9)) (error e))
              (progn (put c 'read-only nil) (put c 'inhibit-read-only t)
                (let ((buffer-read-only t)) (condition-case e (add-text-properties 1 4 '(p 9)) (error (car e))))) (text-properties-at 1)
              (progn (put c 'inhibit-read-only nil) (add-text-properties 1 4 '(alternate locked))
                (let ((char-property-alias-alist '((read-only alternate)))) (condition-case e (add-text-properties 1 4 '(p 10)) (error e))))))
        (put c 'read-only nil) (put c 'inhibit-read-only nil))) '(nil t))"#,
    r#"(mapcar (lambda (c) (with-temp-buffer (insert "abc") (add-text-properties 1 4 (list 'category c)) (add-text-properties 1 4 '(p 8)))) '(7 "c" [7]))"#,
    r#"(with-temp-buffer (insert "abc") (put 'tpw-nil 'read-only 'locked) (add-text-properties 1 4 '(category tpw-nil read-only nil)) (add-text-properties 1 4 '(p 8)))"#,
    r#"(with-temp-buffer (insert "abc") (put 'tpw-sel 'read-only 'locked) (add-text-properties 1 4 '(category tpw-sel))
        (mapcar (lambda (inhibit) (let ((inhibit-read-only inhibit)) (condition-case e (add-text-properties 1 4 '(p 8)) (error e)))) '((other) (locked))))"#,
    // `overriding-plist-environment' decides a category's properties; a write
    // of what is there already asks nothing.
    r#"(with-temp-buffer (insert "abc") (put 'tpw-env 'read-only 'locked) (let ((inhibit-read-only t)) (add-text-properties 1 4 '(category tpw-env p 9)))
        (list (let ((overriding-plist-environment '((tpw-env read-only nil)))) (condition-case e (add-text-properties 1 4 '(p 8)) (error e)))
              (progn (put 'tpw-env 'read-only nil) (let ((overriding-plist-environment '((tpw-env read-only locked))))
                (list (condition-case e (add-text-properties 1 4 '(p 9)) (error e)) (condition-case e (add-text-properties 1 4 '(p 8)) (error e)))))
              (let ((overriding-plist-environment '((tpw-env inhibit-read-only t))) (buffer-read-only t))
                (condition-case e (add-text-properties 1 4 '(p 7)) (error (car e)))) (text-properties-at 1)))"#,
    // An alias reads the text's own properties, never its category's; dotted
    // lists; a read-only buffer refuses a range not all `inhibit-read-only'.
    r#"(with-temp-buffer (insert "abc") (put 'tpw-alias 'alternate 'locked) (add-text-properties 1 4 '(category tpw-alias))
        (list (let ((char-property-alias-alist '((read-only alternate)))) (condition-case e (add-text-properties 1 4 '(p 8)) (error e)))
              (add-text-properties 1 4 '(alternate locked))
              (let ((char-property-alias-alist '((read-only alternate) . tail))) (condition-case e (add-text-properties 1 4 '(p 9)) (error e)))
              (let ((char-property-alias-alist '(other . tail))) (condition-case e (add-text-properties 1 4 '(p 9)) (error e)))))"#,
    r#"(with-temp-buffer (insert "abc") (put 'tpw-lift 'alternate t) (add-text-properties 1 4 '(category tpw-lift read-only locked))
        (let ((char-property-alias-alist '((inhibit-read-only alternate))))
          (list (condition-case e (add-text-properties 1 4 '(p 8)) (error e)) (let ((inhibit-read-only t)) (add-text-properties 1 4 '(alternate t)))
                (condition-case e (add-text-properties 1 4 '(p 9)) (error e)) (tpw-plists))))"#,
    r#"(with-temp-buffer (insert "abc") (list (let ((inhibit-read-only '(other . tail))) (add-text-properties 1 4 '(read-only locked)))
        (mapcar (lambda (inhibit) (let ((inhibit-read-only inhibit)) (condition-case e (add-text-properties 1 4 '(p 8)) (error e)))) '((other . tail) (locked . tail)))))"#,
    r#"(with-temp-buffer (insert "abc") (put-text-property 1 2 'inhibit-read-only t)
        (let ((buffer-read-only t)) (list (condition-case e (add-text-properties 1 4 '(p 7)) (error (car e))) (add-text-properties 1 2 '(q 7)) (tpw-plists))))"#,
];

/// Buffer text an inheriting insertion joins: its own properties go before
/// those it inherits, so a plist that inherits nothing reverses, but for
/// text that is the whole buffer's (romacs#162).
const JOINED: &[&str] = &[
    "", r#"(insert "ab")"#, r#"(insert "ab") (goto-char 2)"#, r#"(set-buffer-multibyte nil) (insert "ab")"#,
    r#"(insert (propertize "ab" 'face 'bold 'rear-nonsticky t)) (goto-char 2)"#,
    r#"(insert (propertize "ab" 'face 'bold)) (goto-char 1)"#,
    r#"(insert (propertize "ab" 'face 'bold 'q 1)) (goto-char 2)"#,
    r#"(insert (propertize "b" 'a 1 'b 2)) (goto-char 1)"#,
];

/// Strings of each representation: ASCII held as multibyte, UTF-8, bytes,
/// and characters no UTF-8 holds.
const STRINGS: &[&str] = &[r#"(string-as-multibyte "abc")"#, r#"(copy-sequence "λ🙂z")"#, "(unibyte-string 97 255 98)", "(string 4194281 955 2097152)"];

fn rows() -> Vec<String> {
    let add = |string: &str, start: i32, end: i32, plist: &str| format!("(let ((s {string}))
        (list (condition-case e (add-text-properties {start} {end} {plist} s) (error e)) (tpw-plists s) (multibyte-string-p s) (vconcat s)))");
    let mut rows: Vec<String> = ROWS.iter().map(|&row| row.to_owned()).collect();
    rows.push(format!("(with-temp-buffer {} (list (next-property-change 1 nil 3) (next-property-change 1)
        (previous-property-change 9 nil 7) (previous-property-change 9)))", alternating(4)));
    rows.extend(JOINED.iter().map(|setup| format!("(with-temp-buffer {setup}
        (insert-and-inherit (propertize \"x\" 'a 1 'b 2 'c 3) (propertize \"y\" 'b 2 'd 4) ?z) (tpw-plists))")));
    for string in STRINGS {
        rows.extend([(0, 3), (1, 2), (2, 0), (99, 99), (-1, 2)].map(|(start, end)| add(string, start, end, "'(p 1 q 2)")));
    }
    for plist in ["nil", "'(p nil)", "'(p 1 p 2)", "'(nil 1 t 2)", "'p", "'(p 1 . tail)", "'(p 1 q)"] {
        rows.extend([(0, 3), (99, 99)].map(|(start, end)| add(STRINGS[1], start, end, plist)));
    }
    rows.iter().map(|row| format!("(progn {PLISTS} {row})")).collect()
}

#[test]
fn text_property_writers_answer_as_pinned_gnu() {
    let rows = rows();
    gnu_rows::agree(&rows, rows.len());
}

/// GNU takes any object for a key; Romacs refuses all but symbols, before it
/// writes any of the plist.
#[test]
fn a_plist_with_a_key_that_is_no_symbol_writes_nothing() {
    let mut vm = Vm::new();
    let source = r#"(with-temp-buffer (insert "abc")
        (add-text-properties 1 4 '(p 8))
        (list (condition-case e (add-text-properties 1 4 (list 'p 9 7 10)) (error e)) (text-properties-at 1)))"#;
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), r#"((error "text property keys other than symbols are not implemented") (p 8))"#);
}

#[test]
fn property_values_survive_collection() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    let source = r#"(let* ((value (vector (lambda () 7))) (s (copy-sequence "λ🙂z")))
      (add-text-properties 0 2 (list 'p value 'q nil) s)
      (garbage-collect)
      (list (eq value (get-text-property 1 'p s)) (funcall (aref (get-text-property 0 'p s) 0)) (get-text-property 2 'p s)))"#;
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "(t 7 nil)");
}

/// N pairs of runs with equal properties in alternating orders.
fn alternating(n: usize) -> String {
    format!("(dotimes (_ {n}) (insert (propertize \"a\" 'p 1 'q 2) (propertize \"b\" 'q 2 'p 1)))")
}

/// A numeric LIMIT bounds the walk over runs that differ only in order, as
/// GNU's does: one character's walk costs little beside the whole text's.
// Linux's: it counts instructions, which macOS gives no thread (`romacs-instructions` is nil there).
#[cfg(target_os = "linux")]
#[test]
fn property_change_walks_stop_at_limit() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    vm.eval_source(&format!("(progn (set-buffer (get-buffer-create \"limit\")) {})", alternating(20_000))).unwrap();
    let mut cost = |form: &str| -> f64 {
        let text = vm.eval_source(&format!("(let ((a (romacs-instructions))) (dotimes (_ 50) {form}) (and a (- (romacs-instructions) a)))")).unwrap().display().unwrap();
        text.parse().unwrap_or_else(|_| panic!("no instruction counter (romacs-instructions gave {text})"))
    };
    for (whole, bounded) in [("(next-property-change 1)", "(next-property-change 1 nil 2)"),
                             ("(previous-property-change (point-max))", "(previous-property-change (point-max) nil (1- (point-max)))")] {
        let (all, one) = (cost(whole), cost(bounded));
        assert!(one * 20.0 < all, "{bounded} takes {one} instructions, {whole} {all}");
    }
}
