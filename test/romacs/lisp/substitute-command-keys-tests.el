;;; substitute-command-keys-tests.el --- Plain text and substitutions  -*- lexical-binding: t -*-

;; `substitute-command-keys' makes a string with no `\\', grave accent or
;; apostrophe without its temporary buffer.  The result is the one GNU's
;; loop gives: a fresh multibyte copy with the argument's properties.
;; Plain string expectations are from GNU 45b0f769.

(require 'ert)

(defun substitute-command-keys-tests--shape (string)
  "What callers can see of `substitute-command-keys' of STRING."
  (let ((result (substitute-command-keys string)))
    (list result (eq result string) (multibyte-string-p result)
          (equal-including-properties result string))))

(ert-deftest substitute-command-keys-plain-is-a-fresh-copy ()
  (should (equal (substitute-command-keys-tests--shape "plain text") '("plain text" nil t t)))
  (should (equal (substitute-command-keys-tests--shape "") '("" nil t t)))
  (should (equal (substitute-command-keys-tests--shape "λ multibyte") '("λ multibyte" nil t t)))
  (should-not (substitute-command-keys nil)))

(ert-deftest substitute-command-keys-plain-keeps-properties ()
  (let ((faced (propertize "λ faced" 'face 'italic 'x 1))
        (part (concat "x" (propertize "y" 'help-echo "h"))))
    (should (equal-including-properties (substitute-command-keys faced) faced))
    (should (equal-including-properties (substitute-command-keys part) part))))

(ert-deftest substitute-command-keys-plain-unibyte-becomes-multibyte ()
  (let ((ascii (string-to-unibyte "unibyte ascii"))
        (raw (string-to-unibyte "raw \377 byte"))
        (faced (let ((u (string-to-unibyte "uni prop"))) (put-text-property 0 3 'face 'bold u) u)))
    (should (equal (substitute-command-keys-tests--shape ascii) '("unibyte ascii" nil t t)))
    ;; A raw byte becomes its eight-bit character, as an insert makes it.
    (should (equal (substitute-command-keys raw) (string-to-multibyte raw)))
    (should (multibyte-string-p (substitute-command-keys raw)))
    ;; One with properties keeps them (the full loop makes it).
    (should (equal-including-properties (substitute-command-keys faced) faced))
    (should (multibyte-string-p (substitute-command-keys faced)))))

(ert-deftest substitute-command-keys-still-substitutes ()
  (let ((text-quoting-style 'curve))
    (should (equal (substitute-command-keys "has `quote'") "has ‘quote’"))
    (should (equal (substitute-command-keys "it's") "it’s")))
  (should (equal (substitute-command-keys "back\\slash") "back\\slash")))

(ert-deftest substitute-command-keys-mixed-runs ()
  (dolist (case '((curve "‘‘’’" "’") (straight "''''" "'") (grave "``''" "'")))
    (let* ((text-quoting-style (car case))
           (prefix (propertize "λ 文 " 'face 'italic 'help-echo "prefix"))
           (input (concat prefix "``'' it's \\=`x\\=' \\=\\[cmd] \\[bad \\{bad \\<bad \\"))
           (expected (concat prefix (cadr case) " it" (caddr case)
                             "s `x' \\[cmd] \\[bad \\{bad \\<bad \\"))
           (raw (string-to-unibyte "raw \377 '"))
           (result (substitute-command-keys raw)))
      (should (equal-including-properties (substitute-command-keys input) expected))
      (should (multibyte-string-p result))
      (should (equal-including-properties
               result (string-to-multibyte (concat (substring raw 0 -1) (caddr case))))))))

(defvar substitute-command-keys-tests-map)

(ert-deftest substitute-command-keys-key-and-summary-after-text ()
  (let ((substitute-command-keys-tests-map (make-sparse-keymap))
        (input "λ \\<substitute-command-keys-tests-map>press \\[quit-window]!")
        (summary "See \\{substitute-command-keys-tests-map}"))
    (define-key substitute-command-keys-tests-map "q" 'quit-window)
    (define-key substitute-command-keys-tests-map [menu-bar demo]
                '(menu-item "Demo" forward-char))
    (should (equal-including-properties
             (substitute-command-keys input)
             (concat "λ press " (propertize "q" 'face 'help-key-binding
                                            'font-lock-face 'help-key-binding) "!")))
    (should (equal-including-properties (substitute-command-keys input t) "λ press q!"))
    (let ((keys (substitute-command-keys summary))
          (menus (substitute-command-keys summary nil t)))
      (should (string-search "quit-window" keys))
      (should-not (string-search "forward-char" keys))
      (should (string-search "forward-char" menus)))))

(ert-deftest substitute-command-keys-bounds-quote-checks ()
  (let ((text-quoting-style 'curve)
        (plain (make-string 2000 ?x))
        (calls 0))
    (cl-letf (((symbol-function 'text-quoting-style)
               (lambda () (cl-incf calls) text-quoting-style)))
      (should (equal (substitute-command-keys (concat plain "`'")) (concat plain "‘’"))))
    (should (< calls 10))))

;;; substitute-command-keys-tests.el ends here
