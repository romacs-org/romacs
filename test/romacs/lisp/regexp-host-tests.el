;;; regexp-host-tests.el --- Searches through a buffer's own text -*- lexical-binding: t -*-

;;; Commentary:
;; What a search reads from its buffer besides the text: where the pieces
;; of the text join, narrowing, bounds, point, syntax tables and
;; `syntax-table' properties, in multibyte and unibyte text.  The answers
;; are pinned GNU's.

;;; Code:

(require 'cl-lib)
(require 'isearch)
(require 'ert)

(defconst regexp-host-tests--patterns
  '("\\_<x[^a]"
    "\\(\\w+\\)\\s."
    "\\(\\S_\\)\\=\\(a\\|b\\)*"
    "\\(?:a\\|\\s_\\)+\n"
    "\\ba\\{3,\\}?\\B"
    "\\s_\\(\\w\\) \\(a\\|b\\)*$")
  "Each reads syntax, point or a line's end next to a loop.")

(defconst regexp-host-tests--answers
  '((4149 4147 4149) (3992 3992 3994) (4149 4147 4149) (5675 5675 5677)
    (5038 5036 5038) (4146 4143 4146 4143 4145)
    (3989 3989 3991 3989 3990) (4146 4143 4146 4143 4145)
    (5672 5672 5674 5672 5673) (5035 5032 5035 5032 5034) (nil)
    (3999 3999 4000 3999 4000) (nil) (5699 5699 5700 5699 5700) (nil)
    (4143 4000 4143) (3986 3986 3988) (4143 4000 4143) (5669 5669 5671)
    (5032 5001 5032) (4289 4150 4289) (3995 3995 4000) (4289 4150 4289)
    (5678 5678 5699) (5030 5006 5030)
    (4290 4147 4290 4148 4149 4289 4290)
    (3830 3830 3987 3831 3832 3986 3987)
    (4290 4147 4290 4148 4149 4289 4290)
    (5675 5675 5700 5676 5677 5699 5700)
    (5130 5036 5130 5037 5038 5129 5130))
  "Per pattern, `regexp-host-tests--searches' in GNU 32.0.50.")

(defun regexp-host-tests--fill (unibyte)
  "Fill the buffer from the end, so that its text is in pieces."
  (when unibyte (set-buffer-multibyte nil))
  (dotimes (n 40)
    (goto-char 1)
    (insert (if unibyte "a-b x\351 " "a-b xé ") (make-string (* 7 n) ?a) "\n"))
  (let ((table (make-syntax-table)))
    (modify-syntax-entry ?x "_" table)
    (modify-syntax-entry ?- "w" table)
    (modify-syntax-entry ?b "." table)
    (set-syntax-table table))
  (setq-local parse-sexp-lookup-properties t)
  (put-text-property 3 5 'syntax-table '(1))
  (put-text-property 5000 5006 'syntax-table '(3))
  (narrow-to-region 3 5700))

(defun regexp-host-tests--searches (re)
  "Search for RE from several places: value and match data of each."
  (cl-loop for (search from bound) in '((re-search-forward 4000) (re-search-backward 4000)
                                        (re-search-forward 4000 5003) (re-search-backward 5700 4990)
                                        (re-search-forward 5001))
           do (goto-char from) (set-match-data nil)
           collect (cons (funcall search re bound t) (seq-filter #'integerp (match-data t)))))

(ert-deftest regexp-host-searches-answer-as-gnu ()
  "Multibyte and unibyte text give the same positions."
  (dolist (unibyte '(nil t))
    (with-temp-buffer
      (regexp-host-tests--fill unibyte)
      (should (equal (mapcan #'regexp-host-tests--searches regexp-host-tests--patterns)
                     regexp-host-tests--answers)))))

(ert-deftest regexp-host-folds-as-the-case-table ()
  "A search that ignores case takes a letter for what the case table says.
Greek has a second small sigma for the end of a word, so \"οδος\" is \"ΟΔΟΣ\" by
that table only, not by lower case."
  (let ((case-fold-search t) (canon (char-table-extra-slot (standard-case-table) 1)) wrong)
    ;; The table is a Unicode version ahead of the engine from #xa7dd on.
    (cl-loop for code from 0 below #xa7dd
             for same = (aref canon code)
             do (dolist (other (list same (downcase code) (upcase code)))
                  (unless (or (eq other code) (null other) (>= other #xa7dd)
                              (eq (eq same (aref canon other))
                                  (eq (string-match (regexp-quote (string other)) (string code)) 0)))
                    (push (string code other) wrong))))
    (should-not wrong)))

(ert-deftest regexp-host-finds-a-word-with-either-sigma ()
  "Each way to search and to replace takes both sigmas and their capital for one."
  (let ((case-fold-search t) (case-replace t) (search-upper-case nil) (inhibit-message t))
    (dolist (words '(("οδος" "ΟΔΟΣ") ("ΟΔΟΣ" "οδος") ("οδοσ" "Οδος") ("οδος" "οδοσ")))
      (pcase-let ((`(,word ,text) words))
        (dolist (re (list word "οδο[ς]" "οδο[σ]" "οδο[Σ]" "οδο[ρ-τ]" "\\_<οδ[α-ω]+\\_>" "\\(οδος\\|x\\)"))
          (should (equal (string-match re (concat "η " text)) 2)))
        (with-temp-buffer
          (set-window-buffer nil (current-buffer))
          (insert "η " text " αυτή")
          (dolist (search `((search-forward ,word) (re-search-forward ,word) (word-search-forward ,word)
                            (search-backward ,word) (re-search-backward ,word)))
            (goto-char (if (memq (car search) '(search-backward re-search-backward)) (point-max) (point-min)))
            (should (funcall (car search) (cadr search) nil t))
            (should (equal (match-string 0) text)))
          (goto-char (point-min))
          (isearch-forward nil 1)
          (unwind-protect
              (progn (isearch-process-search-string word word)
                     (should isearch-success)
                     (should (= (point) 7)))
            (isearch-done t)))))
    ;; The replacement takes the case of what was found.
    (should (equal (mapcar (lambda (text) (replace-regexp-in-string "οδος" "δρόμος" text)) '("ΟΔΟΣ" "Οδοσ" "οδος"))
                   '("ΔΡΌΜΟΣ" "Δρόμος" "δρόμος")))))

(provide 'regexp-host-tests)
;;; regexp-host-tests.el ends here
