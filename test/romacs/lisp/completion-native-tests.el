;;; completion-native-tests.el --- Native completion contracts -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-fzf)

(defvar buffer-name-history)

(ert-deftest completion-prefix-and-exact-results ()
  (should (equal (try-completion "al" '("alpha" "alpine" "beta")) "alp"))
  (should (eq (try-completion "alpha" '("alpha" "beta")) t))
  (should (equal (all-completions "al" '("alpha" "alpine" "beta"))
                 '("alpha" "alpine"))))

(ert-deftest completion-predicates-survive-collection ()
  (let ((calls nil))
    (should
     (equal (all-completions "a" '("ab" "ac")
                             (lambda (entry)
                               (garbage-collect)
                               (setq calls (cons entry calls))
                               t))
            '("ab" "ac")))
    (should (equal calls '("ac" "ab")))))

(ert-deftest completion-buffer-history-takes-a-name-before-any-prompt ()
  "A package's own buffer reader adds to the history no prompt has used yet."
  (should (boundp 'buffer-name-history))
  (let ((buffer-name-history nil))
    (should (equal (add-to-history 'buffer-name-history "notes") '("notes")))))

(ert-deftest completion-fzf-filters-computed-names-on-either-listing ()
  (let ((completion-styles '(fzf)) (completion-ignore-case t))
    (dolist (query '("!foo" "FOO"))
      (dolist (needs-input '(nil t))
        (let ((table (completion-table-dynamic
                      (lambda (input)
                        (unless (and needs-input (equal input ""))
                          '("!foo" "foo"))))))
          (should-not (completion-all-completions query table nil (length query))))))))

(ert-deftest completion-fzf-asks-beyond-recent-names-only-on-a-miss ()
  (let* ((completion-styles '(fzf))
         calls
         (table (completion-table-dynamic
                 (lambda (input)
                   (push input calls)
                   (if (equal input "") '("recent") '("foo" "foobar"))))))
    (should (equal (completion-all-completions "rec" table nil 3) '("recent")))
    (should (equal calls '("")))
    (should (equal (completion-all-completions "fo" table
                                              (lambda (name) (not (equal name "foobar"))) 2)
                   '("foo")))
    (should (equal calls '("fo" "" "")))))

(ert-deftest completion-fzf-respects-regexps-on-both-listings ()
  (let ((completion-styles '(fzf)) (completion-regexp-list '("zzz")))
    (dolist (needs-input '(nil t))
      (let ((table (completion-table-dynamic
                    (lambda (input)
                      (unless (and needs-input (equal input ""))
                        '("foo" "foobar" "bar"))))))
        (should-not (completion-all-completions "fo" table nil 2))))))

(ert-deftest completion-fzf-eshell-offers-lisp-after-a-command-miss ()
  (require 'esh-mode)
  (with-temp-buffer
    (eshell-mode)
    (insert "find-fil")
    (let ((completion-styles '(fzf)) (exec-path nil))
      (pcase-let ((`(,beg ,end ,table . ,props) (pcomplete-completions-at-point)))
        (should (member "find-file"
                        (completion-all-completions (buffer-substring beg end) table
                                                    (plist-get props :predicate) (- end beg))))))))

;;; completion-native-tests.el ends here
