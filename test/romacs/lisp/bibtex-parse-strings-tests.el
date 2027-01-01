;;; bibtex-parse-strings-tests.el --- The strings BibTeX knows -*- lexical-binding: t; -*-

;;; Commentary:
;; `bibtex-parse-strings' remembers the keys it has in a hash table.  These
;; tests hold that table to `assoc-string', which decides what one key is.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'bibtex)

(defmacro bibtex-parse-strings-tests--in (text &rest body)
  "Run BODY in a BibTeX buffer holding TEXT."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (bibtex-mode)
     ,@body))

(defun bibtex-parse-strings-tests--scan (known add)
  "Return the strings of this buffer and ADD ahead of KNOWN.
Look each key up in the whole list."
  (let ((strings (and add (not (functionp known)) known))
        bounds)
    (when (listp add)
      (dolist (string add)
        (unless (assoc-string (car string) strings t)
          (push string strings))))
    (save-excursion
      (goto-char (point-min))
      (while (setq bounds (bibtex-search-forward-string))
        (let ((key (bibtex-reference-key-in-string bounds)))
          (unless (assoc-string key strings t)
            (push (cons key (bibtex-text-in-string bounds t)) strings)))
        (goto-char (bibtex-end-of-text-in-string bounds))))
    strings))

(ert-deftest bibtex-parse-strings-first-definition-wins ()
  "What was known comes last and wins, then ADD, then the buffer."
  (bibtex-parse-strings-tests--in
      "@String{b = {4}}\n@String{C = {5}}\n@String{c = {6}}\n@String{D = {7}}\n"
    (let* ((known (list (cons "A" "1")))
           (add (list (cons "a" "2") (cons "B" "3") (cons "b" "3b")))
           (strings (progn (setq bibtex-strings known)
                           (bibtex-parse-strings add))))
      (should (eq strings bibtex-strings))
      (should (equal strings '(("D" . "7") ("C" . "5") ("B" . "3") ("A" . "1"))))
      (should (eq (nth 2 strings) (nth 1 add)))
      (should (eq (nthcdr 3 strings) known)))))

(ert-deftest bibtex-parse-strings-matches-a-scan-of-the-list ()
  "Every way to ask gives what looking each key up in the list gives."
  (let ((rng (cl-make-random-state 17))
        (names '("a" "A" "b" "B" "ab" "aB" "ß" "ss" "SS" "ẞ" "σ" "ς" "Σ"
                 "ı" "i" "İ" "é" "É" "ǆ" "ǅ" "Ǆ" "ŉ" "ſ" "s")))
    (cl-flet ((pairs (n) (cl-loop repeat n for i from 0 collect
                                  (cons (nth (cl-random (length names) rng) names)
                                        (format "v%d" i)))))
      (dotimes (round 60)
        (let ((known (pairs (cl-random 8 rng)))
              (text (mapconcat (lambda (pair)
                                 (format "@String{%s = {%s}}\n"
                                         (car pair) (cdr pair)))
                               (pairs (if (= round 0) 0 (cl-random 20 rng))))))
          (bibtex-parse-strings-tests--in text
            (dolist (known (list nil known #'ignore))
              (dolist (add (list nil t (pairs (cl-random 8 rng))))
                (setq bibtex-strings known)
                (should (equal (bibtex-parse-strings add)
                               (bibtex-parse-strings-tests--scan
                                known add)))))))))))

(defun bibtex-parse-strings-tests--check-folding (strings)
  "Check that STRINGS fold alike just when `assoc-string' finds them equal."
  (dolist (a strings)
    (dolist (b strings)
      (unless (eq (equal (bibtex--fold-key a) (bibtex--fold-key b))
                  (and (assoc-string a (list b) t) t))
        (ert-fail (list "folds otherwise" a b))))))

(ert-deftest bibtex-fold-key-is-the-folding-of-assoc-string ()
  "Folded keys are equal when `assoc-string' finds the keys equal."
  (let ((strings (append
                  '("" "a" "A" "ab" "AB" "aB" "ba" "z" "Z" "ß" "ẞ" "ss" "SS"
                    "Ss" "σς" "ΣΣ" "σσ" "ς" "Σ" "ı" "I" "i" "İ" "ſ" "s" "S"
                    "ﬁ" "FI" "ŉ" "ʼN" "ǆ" "ǅ" "Ǆ" "µ" "μ" "Μ" "é" "É" "ÿ"
                    "Ÿ" "e\u0301" "\x3fffe9")
                  (list (unibyte-string ?a) (unibyte-string 233)
                        (unibyte-string 201) (unibyte-string ?A 233)
                        (propertize "a" 'face 'bold)))))
    (with-temp-buffer
      (bibtex-parse-strings-tests--check-folding strings)
      ;; A table of the buffer's own, in which z is the small form of A,
      ;; and a letter stands alone.
      (let* ((table (copy-case-table (standard-case-table)))
             (up (copy-sequence (char-table-extra-slot table 0))))
        (aset up ?z ?A)
        (aset up ?é ?é)
        (set-char-table-extra-slot table 0 up)
        (set-case-table table)
        (should (equal (bibtex--fold-key "z") (bibtex--fold-key "A")))
        (bibtex-parse-strings-tests--check-folding strings)
        ;; One that pairs raw bytes.
        (set-case-syntax-pair #x3fffc9 #x3fffe9 table)
        (should (equal (bibtex--fold-key (unibyte-string 201))
                       (bibtex--fold-key (unibyte-string 233))))
        (bibtex-parse-strings-tests--check-folding strings)))))

(ert-deftest bibtex-fold-key-agrees-on-every-cased-letter ()
  "Each letter with another case folds to it as `assoc-string' has it."
  (let ((cased 0))
    (with-temp-buffer
      (cl-loop for char from 0 to #x1ffff do
               (let ((other (upcase char)))
                 (unless (and (= other char) (= (downcase char) char))
                   (cl-incf cased)
                   (dolist (mate (list (string other) (string (downcase char))
                                       (upcase (string char))))
                     (unless (eq (equal (bibtex--fold-key (string char))
                                        (bibtex--fold-key mate))
                                 (and (assoc-string (string char) (list mate) t)
                                      t))
                       (ert-fail (list "folds otherwise" char mate))))))))
    (should (> cased 2000))))

(ert-deftest bibtex-parse-strings-in-a-unibyte-buffer-with-its-own-table ()
  "A table that pairs two raw bytes does not pair the letters of their codes."
  (let ((file (make-temp-file "bibtex-strings-" nil ".bib"))
        ;; It has no case for é and É themselves.
        (table (copy-case-table ascii-case-table)))
    (unwind-protect
        (let ((bibtex-string-files (list file))
              (bibtex-predefined-strings nil)
              (coding-system-for-read 'utf-8)
              (coding-system-for-write 'utf-8))
          (write-region "@String{é = {lower}}\n@String{É = {upper}}\n"
                        nil file nil 'silent)
          (set-case-syntax-pair #x3fffc9 #x3fffe9 table)
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert "@String{j = {first}}\n@String{J = {second}}\n")
            (bibtex-mode)
            (set-case-table table)
            (should (equal (bibtex-strings)
                           '(("j" . "first") ("É" . "upper") ("é" . "lower"))))
            (let ((known (list (cons "É" "0"))))
              (dolist (add '(t (("é" . "1") ("É" . "2") ("J" . "3"))))
                (setq bibtex-strings known)
                (should (equal (bibtex-parse-strings add)
                               (bibtex-parse-strings-tests--scan
                                known add)))))))
      (delete-file file))))

(ert-deftest bibtex-parse-strings-abort-leaves-the-old-strings ()
  "Input after a new definition aborts, and nothing half done is kept."
  (bibtex-parse-strings-tests--in "@String{b = {1}}\n@String{c = {2}}\n"
    (let ((known (list (cons "A" "0")))
          (asked 0)
          (read 0)
          (text (symbol-function 'bibtex-text-in-string)))
      (setq bibtex-strings known)
      (goto-char 5)
      (string-match "b" "abc")
      (cl-letf (((symbol-function 'input-pending-p)
                 (lambda (&rest _) (> (cl-incf asked) 1)))
                ((symbol-function 'bibtex-text-in-string)
                 (lambda (&rest args) (cl-incf read) (apply text args))))
        (should (eq (bibtex-parse-strings '(("x" . "y")) t) 'aborted)))
      (should (equal (list asked read) '(2 1)))
      (should (eq bibtex-strings known))
      (should (equal known '(("A" . "0"))))
      (should (= (point) 5))
      (should (equal (match-data) '(1 2))))))

(ert-deftest bibtex-parse-strings-reads-string-files-and-expands ()
  "The first use takes the strings of a file, and later values expand them."
  (let ((file (make-temp-file "bibtex-strings-" nil ".bib"
                              "@String{pub = {Press}}\n@String{PUB = {No}}\n")))
    (unwind-protect
        (let ((bibtex-string-files (list file))
              (bibtex-predefined-strings '(("jan" . "January"))))
          (bibtex-parse-strings-tests--in "@String{Pub = {Mine}}\n"
            (should (functionp bibtex-strings))
            (should (equal (bibtex-strings)
                           '(("pub" . "Press") ("jan" . "January"))))
            (goto-char (point-max))
            (insert "@String{full = PUB # { of } # jan}\n")
            (let ((bibtex-expand-strings t))
              (should (equal (car (bibtex-parse-strings t))
                             '("full" . "Press of January"))))))
      (delete-file file))))

(ert-deftest bibtex-parse-strings-scans-no-list-for-a-key ()
  "No key is looked up by going through the strings there are."
  (let ((scans 0)
        (assoc-string (symbol-function 'assoc-string)))
    (cl-letf (((symbol-function 'assoc-string)
               (lambda (&rest args) (cl-incf scans) (apply assoc-string args))))
      (dolist (size '(50 200))
        (bibtex-parse-strings-tests--in
            (mapconcat (lambda (i) (format "@String{k%d = {v}}\n" i))
                       (number-sequence 1 size))
          (let ((known '(("known" . "v")))
                (add '(("added" . "v"))))
            (setq scans 0 bibtex-strings known)
            (should (= (length (bibtex-parse-strings add)) (+ size 2)))
            (should (= scans 0))
            ;; The counter counts.
            (bibtex-parse-strings-tests--scan known add)
            (should (= scans (1+ size)))))))))

(provide 'bibtex-parse-strings-tests)

;;; bibtex-parse-strings-tests.el ends here
