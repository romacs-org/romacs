;;; mail-address-list-tests.el --- The addresses of mail aliases and abbrevs  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'mailabbrev)
(require 'mailalias)

(defun mail-address-list-tests--alias (definition mailrc)
  "What `define-mail-alias' stores for DEFINITION, from a mailrc file if MAILRC."
  (let ((mail-personal-alias-file nil)
        (mail-aliases nil)
        (mail-names nil))
    (define-mail-alias "Team" definition mailrc)
    (cdr (assoc "Team" mail-aliases))))

(defun mail-address-list-tests--abbrev (definition mailrc)
  "What `define-mail-abbrev' stores for DEFINITION, from a mailrc file if MAILRC."
  (let ((mail-personal-alias-file nil)
        (mail-abbrev-aliases-need-to-be-resolved nil)
        (mail-abbrevs (make-abbrev-table)))
    (define-mail-abbrev "Team" definition mailrc)
    (should mail-abbrev-aliases-need-to-be-resolved)
    (abbrev-expansion "team" mail-abbrevs)))

(defconst mail-address-list-tests--cases
  '((nil "" "")
    (nil " ,\t\n, " "")
    (nil "ann@x.org" "ann@x.org")
    (nil " ,ann@x.org , bob@x.org,,\n\tcy@x.org,\n" "ann@x.org, bob@x.org, cy@x.org")
    ;; Spaces do not separate addresses here.
    (nil "ann bob, cy" "ann bob, cy")
    ;; A quoted name keeps its commas, wherever it stands.
    (nil "\"Lee, Ann\" <ann@x.org>, bob@x.org" "\"Lee, Ann\" <ann@x.org>, bob@x.org")
    (nil "bob@x.org, \"Lee, Ann\" <ann@x.org>" "bob@x.org, \"Lee, Ann\" <ann@x.org>")
    (nil "\"Lee, Ann\" <ann@x.org>, \"Poe, Bob\" <bob@x.org>"
         "\"Lee, Ann\" <ann@x.org>, \"Poe, Bob\" <bob@x.org>")
    ;; Only a name that needs quotes gets them.
    (nil "Ann Lee <ann@x.org>, Dr. Bob Poe  <bob@x.org>"
         "Ann Lee <ann@x.org>, \"Dr. Bob Poe\" <bob@x.org>")
    ;; An open quote is text, and the comma after it separates.
    (nil "\"Lee, Ann <ann@x.org>" "\"Lee, Ann <ann@x.org>")
    (t "" "")
    (t "ann bob@x.org\tcy@x.org, dee" "ann, bob@x.org, cy@x.org, dee")
    (t "\"Ann Lee <ann@x.org>\" bob" "Ann Lee <ann@x.org>, bob")
    (t "bob \"Lee, Ann <ann@x.org>\" \"Dr. Poe <poe@x.org>\""
       "bob, \"Lee, Ann\" <ann@x.org>, \"Dr. Poe\" <poe@x.org>")
    ;; A quote after a backslash does not end the address.
    (t "\"a \\\" b\" cy" "a \\\" b, cy")
    (t "ann \"bob cy" "ann, bob cy"))
  "Each (MAILRC DEFINITION STORED).")

(ert-deftest mail-address-list-of-a-definition ()
  "Aliases and abbrevs read the same addresses from a definition."
  (pcase-dolist (`(,mailrc ,definition ,stored) mail-address-list-tests--cases)
    (ert-info ((format "%S, mailrc %S" definition mailrc))
      (should (equal (mail-address-list-tests--alias definition mailrc) stored))
      (should (equal (or (mail-address-list-tests--abbrev definition mailrc) "") stored)))))

(ert-deftest mail-address-list-separator-is-for-abbrevs ()
  (let ((mail-alias-separator-string ",\n    "))
    (should (equal (mail-address-list-tests--alias "ann, bob" nil) "ann, bob"))
    (should (equal (mail-address-list-tests--abbrev "ann, bob" nil) "ann,\n    bob"))))

;;; mail-address-list-tests.el ends here
