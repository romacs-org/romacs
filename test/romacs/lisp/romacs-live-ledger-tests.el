;;; romacs-live-ledger-tests.el --- What the live-update ledger says after a failure  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A file that fails to load leaves the session on the copy it had.  The
;; next update must still know that copy, and what else waits.

;;; Code:

(eval-and-compile
  (add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
  (require 'romacs-live-tests))

(defun romacs-live-ledger-tests--lib (name value)
  "The text of library NAME, whose function NAME-f gives VALUE."
  (romacs-live-tests--file name (format "(defun %s-f () %s)" name value)))

(defun romacs-live-ledger-tests--action (report path)
  (plist-get (romacs-live-tests--row report path) :action))

;;;; The copy that loaded whole

(ert-deftest romacs-live-ledger-a-patched-file-loads-again-after-a-failure ()
  ;; The failed copy is in no load-history entry: the one before it is.
  (romacs-live-tests--with fx
      `(("lisp/rll-fw.el" . ,(romacs-live-ledger-tests--lib "rll-fw" 1)))
    (require 'rll-fw)
    (let ((path "lisp/rll-fw.el"))
      (romacs-live-tests--edit fx path (romacs-live-ledger-tests--lib "rll-fw" 2))
      (romacs-live-tests--update fx)
      (dolist (_ '(once again))
        (romacs-live-tests--edit fx path (romacs-live-tests--file "rll-fw" "(error \"broken\")"))
        (should (equal (plist-get (romacs-live-tests--update fx) :failed) path)))
      (romacs-live-tests--edit fx path (romacs-live-ledger-tests--lib "rll-fw" 3))
      (should (eq (romacs-live-ledger-tests--action (romacs-live-tests--update fx) path) 'load))
      (should (= (funcall 'rll-fw-f) 3))
      (should (eq (plist-get (romacs-live--entry path) :state) 'loaded)))))

(ert-deftest romacs-live-ledger-a-failed-patch-goes-back-to-the-build ()
  (romacs-live-tests--with fx
      `(("lisp/rll-bk.el" . ,(romacs-live-ledger-tests--lib "rll-bk" 1)))
    (require 'rll-bk)
    (let ((path "lisp/rll-bk.el"))
      (romacs-live-tests--edit fx path (romacs-live-ledger-tests--lib "rll-bk" 2))
      (romacs-live-tests--update fx)
      (romacs-live-tests--edit fx path (romacs-live-tests--file "rll-bk" "(error \"broken\")"))
      (romacs-live-tests--update fx)
      (romacs-live-tests--git (plist-get fx :src) "checkout" "--" path)
      (should (eq (romacs-live-ledger-tests--action (romacs-live-tests--update fx) path) 'revert))
      (should (= (funcall 'rll-bk-f) 1))
      (should-not romacs-live-ledger))))

(ert-deftest romacs-live-ledger-a-staged-file-required-then-broken-loads-again ()
  (romacs-live-tests--with fx
      `(("lisp/rll-sr.el" . ,(romacs-live-ledger-tests--lib "rll-sr" 1)))
    (let ((path "lisp/rll-sr.el"))
      (romacs-live-tests--edit fx path (romacs-live-ledger-tests--lib "rll-sr" 2))
      (romacs-live-tests--update fx)
      (require 'rll-sr)
      (should (= (funcall 'rll-sr-f) 2))
      (romacs-live-tests--edit fx path (romacs-live-tests--file "rll-sr" "(error \"broken\")"))
      (romacs-live-tests--update fx)
      (romacs-live-tests--edit fx path (romacs-live-ledger-tests--lib "rll-sr" 3))
      (romacs-live-tests--update fx)
      (should (= (funcall 'rll-sr-f) 3)))))

(ert-deftest romacs-live-ledger-a-first-failure-is-compared-with-the-build ()
  ;; The retry's text is compared with what the session had, not with the
  ;; failed copy: the changed literal reaches its variable.
  (romacs-live-tests--with fx
      `(("lisp/rll-lt.el" . ,(romacs-live-tests--file "rll-lt" "(defvar rll-lt-v 1)")))
    (require 'rll-lt)
    (romacs-live-tests--edit fx "lisp/rll-lt.el" (romacs-live-tests--file "rll-lt" "(defvar rll-lt-v 2)" "(error \"broken\")"))
    (romacs-live-tests--update fx)
    (romacs-live-tests--edit fx "lisp/rll-lt.el" (romacs-live-tests--file "rll-lt" "(defvar rll-lt-v 2)"))
    (romacs-live-tests--update fx)
    (should (= (symbol-value 'rll-lt-v) 2))))

(provide 'romacs-live-ledger-tests)
;;; romacs-live-ledger-tests.el ends here
