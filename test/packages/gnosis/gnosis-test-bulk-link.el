;;; gnosis-test-bulk-link.el --- Bulk link tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for replacing a string with an ID link, leaving
;; existing links alone.  The tested functions are pure.

;;; Code:

(require 'ert)

(require 'gnosis-utils)

;; (TEXT STRING RESULT), with RESULT nil when nothing may change.
(defconst gnosis-test-bulk-link--rows
  '(("" "Emacs" nil)
    ("Vim is great" "Emacs" nil)
    ("Learn about [[id:abc][Emacs]] today" "Emacs" nil)
    ("See [[id:emacs-ref][editor]]" "emacs" nil)
    ("See [[Emacs]] for info" "Emacs" nil)
    ("emacs and Emacs" "Emacs" "[[id:n][emacs]] and [[id:n][Emacs]]")
    ("Use C-x C-f (find-file) to open" "(find-file)"
     "Use C-x C-f [[id:n][(find-file)]] to open")
    ("x*y xxy" "x*y" "[[id:n][x*y]] xxy")
    ("[[id:a][x]] foo [[id:b][y]]" "foo"
     "[[id:a][x]] [[id:n][foo]] [[id:b][y]]")
    ("foo[[id:a][bar]]foo" "foo" "[[id:n][foo]][[id:a][bar]][[id:n][foo]]")
    ("Emacs: [[id:a][Emacs Lisp]] and Emacs [[id:b][bar]]" "Emacs"
     "[[id:n][Emacs]]: [[id:a][Emacs Lisp]] and [[id:n][Emacs]] [[id:b][bar]]")))

(ert-deftest gnosis-test-bulk-link-replacement ()
  "Replace every occurrence outside links, keeping its casing."
  (pcase-dolist (`(,text ,string ,result) gnosis-test-bulk-link--rows)
    (ert-info ((format "%S %S" text string))
      (should (eq (not (not (gnosis-utils-string-outside-links-p text string)))
                  (not (not result))))
      (pcase-let ((`(,modified . ,new)
                   (gnosis-utils-replace-string-with-link text string "n")))
        (should (eq (not (not modified)) (not (not result))))
        (should (equal new (or result text)))))))

(provide 'gnosis-test-bulk-link)

;;; gnosis-test-bulk-link.el ends here
