;;; romacs-truncate-tests.el --- Text kept within its width -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'romacs-truncate)
(require 'romacs-attach)
(require 'romacs-layer)

(defconst romacs-truncate-tests--long "abcdefghijklmnop.txt")

(ert-deftest romacs-truncate-never-passes-its-width ()
  (let ((truncate-string-ellipsis "..."))
    (dotimes (width 12)
      (should (<= (string-width (romacs-truncate romacs-truncate-tests--long width)) width)))))

(ert-deftest romacs-truncate-keeps-the-ellipsis-only-with-room-for-text ()
  (let ((truncate-string-ellipsis "..."))
    (should (equal (romacs-truncate "abcdefgh" 2) "ab"))
    (should (equal (romacs-truncate "abcdefgh" 3) "abc"))
    (should (equal (romacs-truncate "abcdefgh" 4) "a..."))
    (should (equal (romacs-truncate "abc" 8) "abc"))
    (should (equal (romacs-truncate "abc" -1) ""))
    (should (equal (romacs-truncate "abc" 5 ?\s) "abc  "))))

(ert-deftest romacs-truncate-string-to-width-has-no-room-for-the-ellipsis ()
  "It is left out, rather than all of the string kept beside it."
  (should (equal (truncate-string-to-width "abcdefgh" 0 nil nil "...") ""))
  (should (equal (truncate-string-to-width "abcdefgh" 2 nil nil "...") "ab"))
  (should (equal (truncate-string-to-width "ab中文cd" 5 2 ?. "日本") "中."))
  (should (equal (truncate-string-to-width "中文" 1 1 nil "...") ""))
  (should (equal (truncate-string-to-width "abcdefgh" 3 nil nil "...") "...")))

(defconst romacs-truncate-tests--characters
  '("a" " " "Ω" "é" "漢" "س" "क्षि" "e\u0301" "1\ufe0f\u20e3" "👋🏽" "🇬🇷" "🇺🇸"
    "👨\u200d👩\u200d👧" "👩🏽\u200d🤝\u200d👨🏿" "🏳\ufe0f\u200d🌈")
  "Texts each drawn whole, that never join the one beside them.")

(defun romacs-truncate-tests--fitting (characters width)
  "The most of CHARACTERS, from the first, that fit WIDTH, one at a time."
  (let (shown)
    (while (and characters (<= (string-width (apply #'concat (reverse (cons (car characters) shown)))) width))
      (push (pop characters) shown))
    (nreverse shown)))

(ert-deftest romacs-truncate-cuts-between-whole-characters ()
  "A cut is the most whole characters that fit, from either end, in any mix."
  (let ((truncate-string-ellipsis "…") (state (cl-make-random-state 7))
        (characters (vconcat romacs-truncate-tests--characters)))
    (dotimes (_ 400)
      (let* ((kinds (1+ (cl-random (length characters) state)))
             (mix (cl-loop repeat (cl-random 90 state) collect (aref characters (cl-random kinds state))))
             (text (apply #'concat mix)) (width (cl-random 40 state))
             (fits (<= (string-width text) width))
             (head (apply #'concat (romacs-truncate-tests--fitting mix (if fits width (1- width)))))
             (tail (apply #'concat (nreverse (romacs-truncate-tests--fitting (reverse mix) (if fits width (1- width)))))))
        (when (or fits (> width 1))
          (ert-info ((format "%S in %d" text width))
            (should (equal (romacs-truncate text width) (if fits text (concat head "…"))))
            (should (equal (romacs-truncate-start text width) (if fits text (concat "…" tail))))
            (should (<= (string-width (romacs-truncate-words text width)) width))))))))

(ert-deftest romacs-truncate-a-row-of-flags-pairs-from-its-start ()
  (let ((truncate-string-ellipsis "…") (flags (apply #'concat (make-list 200 "🇬🇷"))))
    (should (equal (romacs-truncate-start (concat "x" flags) 6) "…🇬🇷🇬🇷"))
    (should (equal (romacs-truncate-start (concat flags "🇬") 4) "…🇬🇷🇬"))))

(ert-deftest romacs-truncate-start-never-begins-inside-a-character ()
  "Wherever in a character of several the part read of a text begins."
  (let ((truncate-string-ellipsis "…") (people "👩🏽\u200d🤝\u200d👨🏿"))
    (dotimes (n 80)
      (let ((end (concat (make-string n #x301) "xxx")))
        (should (equal (romacs-truncate-start (concat "漢漢漢" people "a" end) 7) (concat "…" people "a" end)))
        (should (equal (romacs-truncate-start (concat "漢漢漢" people "a" end) 6) (concat "…a" end)))))))

(ert-deftest romacs-truncate-words-keeps-a-key-and-the-face-at-the-cut ()
  (let ((truncate-string-ellipsis "…"))
    (dolist (case '(("  +  Add something long" 6 "  +…") ("  ->  Next item very long" 7 "  ->…")
                    ("foo, bar baz" 7 "foo…") ("write C++ code" 11 "write C++…")))
      (should (equal (romacs-truncate-words (car case) (nth 1 case)) (nth 2 case))))
    (should-not (text-properties-at 3 (romacs-truncate-words "abcdef" 4)))
    (should (eq (get-text-property 3 'face (romacs-truncate-words (concat "a" (propertize "bcdef" 'face 'bold)) 4)) 'bold))))

(ert-deftest romacs-truncate-words-ends-one-alike-in-every-buffer ()
  "A newline is no whitespace to the syntax table of a program."
  (let ((truncate-string-ellipsis "…") (text "wonderful day\nsomething"))
    (dolist (table (list (standard-syntax-table) emacs-lisp-mode-syntax-table))
      (with-syntax-table table
        (should (equal (romacs-truncate-words text 20) "wonderful day…"))))))

(ert-deftest romacs-truncate-counts-the-columns-of-the-current-buffer ()
  "A tab, a control, a raw byte and a character shown as others have those
`string-width' counts, from either end."
  (with-temp-buffer
    (let ((truncate-string-ellipsis "…"))
      (setq tab-width 3)
      (dolist (case '(("ab\tcdef" 8 "ab\tcd…" "…\tcdef") ("ab\0cdef" 5 "ab\0…" "…cdef")
                      ("ab\200\377ef" 8 "ab\200\377…" "…\200\377ef")
                      ("αβ\x3fff80\x3fffff\ ef" 8 "αβ\x3fff80…" "…\x3fffff\ ef")))
        (should (equal (romacs-truncate (car case) (nth 1 case)) (nth 2 case)))
        (should (equal (romacs-truncate-start (car case) (nth 1 case)) (nth 3 case))))
      ;; Which is drawn as its characters are.
      (should (equal (romacs-truncate (propertize "abcdef" 'composition '((2))) 4) "abc…"))
      (setq buffer-display-table (make-display-table))
      (aset buffer-display-table ?x [?- ?>])
      (should (equal (romacs-truncate "axxxx" 6) "axx…"))
      (should (equal (romacs-truncate-start "xxxxa" 6) "…xxa")))))

(ert-deftest romacs-truncate-a-line-of-a-longer-text ()
  (let ((truncate-string-ellipsis "…"))
    (should (equal (romacs-first-line nil) ""))
    (should (equal (romacs-first-line " \n\n  first  \nsecond") "first"))
    (should (equal (romacs-first-line "first line\nsecond" 6) "first…"))
    (should (equal (romacs-one-line nil 8) ""))
    (should (equal (romacs-one-line " (a\n   b)\n" 8) "(a b)"))
    (should (equal (romacs-one-line "(a\n   b c d)" 8) "(a b c …"))
    (let ((gap (make-string 9000 ?\n)))
      (should (equal (romacs-one-line (concat "a" gap "b") 8) "a b"))
      (should (equal (romacs-one-line (concat "a" gap) 8) "a")))))

(ert-deftest romacs-truncate-reads-no-more-than-it-shows ()
  (let ((read 0))
    (cl-letf* ((width (symbol-function 'string-width)) (split (symbol-function 'split-string))
               ((symbol-function 'string-width)
                (lambda (string &rest rest) (cl-incf read (length string)) (apply width string rest)))
               ((symbol-function 'split-string)
                (lambda (string &rest rest) (cl-incf read (length string)) (apply split string rest))))
      (dolist (text (list (concat "start " (make-string 50000 ?x) " end")
                          (concat "start " (make-string 50000 ?漢) " end")
                          ;; A newline takes no column.
                          (concat "(list " (apply #'concat (make-list 50 "1\n")) (make-string 50000 ?\n) ")")))
        (dolist (cut '(romacs-truncate romacs-truncate-start romacs-truncate-words romacs-one-line romacs-first-line))
          (setq read 0)
          (funcall cut text 60)
          (ert-info ((format "%s of %S" cut (substring text 0 9))) (should (<= read 600))))))))

(ert-deftest romacs-truncate-a-chip-s-name-fits-its-width ()
  (let ((truncate-string-ellipsis "..."))
    (dotimes (width 24)
      (should (<= (string-width (romacs-truncate-middle "abcdef.txt" width)) width))
      (should (<= (string-width (romacs-truncate-middle romacs-truncate-tests--long width)) width)))
    (should (equal (romacs-truncate-middle romacs-truncate-tests--long 14) "abcd...nop.txt"))))

(ert-deftest romacs-truncate-a-toast-stays-within-its-columns ()
  (let ((truncate-string-ellipsis "...") (romacs-layer-toast-lines 1))
    (dolist (columns '(2 4 5 8 12 30))
      (dolist (row (split-string (romacs-layer--toast-text "Wrote /long/file.txt\nsecond\nthird" columns) "\n"))
        (should (<= (string-width row) columns))))))

(ert-deftest romacs-truncate-a-toast-hangs-under-its-text ()
  (let ((romacs-layer-toast-lines 3) (line (propertize "! one two three" 'wrap-prefix "  ")))
    (should (equal "! one two three" (romacs-layer--toast-text line 15)))
    (should (equal "! one two\n  three" (romacs-layer--toast-text line 9)))
    (should (equal "! one\n  two\n  three" (romacs-layer--toast-text line 7)))
    (should (equal "! one two\nthree" (romacs-layer--toast-text (substring-no-properties line) 10)))
    (let* ((word "abcdefghijklmnopqrstuvwxyz0123456789") (romacs-layer-toast-lines 9)
           (shown (romacs-layer--toast-text (propertize word 'wrap-prefix "  ") 14)))
      (should (equal word (string-replace "\n  " "" shown))))))

(ert-deftest romacs-truncate-a-toast-measures-only-the-rows-it-shows ()
  (let* ((read 0) (width (symbol-function 'romacs-layer--toast-width))
         (romacs-layer-toast-lines 2) (length 60000))
    (cl-letf (((symbol-function 'romacs-layer--toast-width)
               (lambda (string) (cl-incf read (length string)) (funcall width string))))
      ;; One long word is broken row by row, and each break measures what is left.
      (dolist (text (list (make-string length ?x) (mapconcat #'identity (make-list (/ length 6) "hello") " ")
                          (mapconcat #'identity (make-list (/ length 6) "hello") "\n")))
        (setq read 0)
        (should (length= (split-string (romacs-layer--toast-text text 40) "\n") 2))
        (should (< read (* 10 length)))))))

(ert-deftest romacs-truncate-toast-shortens-the-first-widest-path ()
  (let ((truncate-string-ellipsis "..."))
    (dolist (pair '(("a /long/dir/a /long/dir/b" "a /.../a /long/dir/b")
                    ("a /short/a /long/dir/b" "a /short/a /.../b")
                    ("a (/long/dir/b" "a (/.../b")))
      (should (equal (romacs-layer--toast-rows (car pair) (- (length (car pair)) 3))
                     (cdr pair))))))

(provide 'romacs-truncate-tests)
;;; romacs-truncate-tests.el ends here
