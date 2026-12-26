;;; romacs-live-ledger-tests.el --- What the live-update ledger says after a failure  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A file that fails to load leaves the session on the copy it had.  The
;; next update must still know that copy, and what else waits.

;;; Code:

(require 'romacs-live-tests)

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

;;;; A load that did not end

(ert-deftest romacs-live-ledger-a-quit-in-a-setter-leaves-the-file-partial ()
  ;; Back to the build, stopped in the option's setter: not done, and said.
  (romacs-live-tests--with fx
      `(("lisp/rll-op.el" . ,(romacs-live-ledger-tests--option 1)))
    (require 'rll-op)
    (romacs-live-tests--edit fx "lisp/rll-op.el" (romacs-live-ledger-tests--option 2))
    (romacs-live-tests--update fx)
    (should (= (symbol-value 'rll-op-v) 2))
    (romacs-live-tests--git (plist-get fx :src) "checkout" "--" "lisp")
    (put 'rll-op-v 'rll-signal 'quit)
    (romacs-live-tests--update fx)
    (should (= (symbol-value 'rll-op-v) 2))
    (should (string-match-p "Δ1!" (or romacs-live-mode-line "")))
    (put 'rll-op-v 'rll-signal nil)
    (romacs-live-tests--update fx)
    (should (= (symbol-value 'rll-op-v) 1))
    (should-not romacs-live-ledger)))

(defun romacs-live-ledger-tests--option (value)
  "The text of rll-op: an option of standard VALUE whose setter, which its
`defcustom' does not call, signals what its `rll-signal' has."
  (romacs-live-tests--file "rll-op" "(defun rll-op-set (var value) (if (get var 'rll-signal) (signal (get var 'rll-signal) nil) (set-default var value)))"
                           (format "(defcustom rll-op-v %d \"V.\" :type 'integer :set #'rll-op-set
  :initialize #'custom-initialize-default)" value)))

(ert-deftest romacs-live-ledger-a-variable-a-failed-load-made-takes-its-literal ()
  (romacs-live-tests--with fx
      `(("lisp/rll-mk.el" . ,(romacs-live-tests--file "rll-mk")))
    (require 'rll-mk)
    (dolist (value '(1 2))
      (romacs-live-tests--edit fx "lisp/rll-mk.el" (romacs-live-tests--file "rll-mk" (format "(defvar rll-mk-v %d)" value) "(error \"broken\")"))
      (romacs-live-tests--update fx))
    (romacs-live-tests--edit fx "lisp/rll-mk.el" (romacs-live-tests--file "rll-mk" "(defvar rll-mk-v 3)"))
    (romacs-live-tests--update fx)
    (should (= (symbol-value 'rll-mk-v) 3))))

(ert-deftest romacs-live-ledger-a-failed-load-made-no-value-the-user-set ()
  (romacs-live-tests--with fx
      `(("lisp/rll-us.el" . ,(romacs-live-tests--file "rll-us" "(defvar rll-us-v 1)")))
    (require 'rll-us)
    (set 'rll-us-v 2)
    (romacs-live-tests--edit fx "lisp/rll-us.el" (romacs-live-tests--file "rll-us" "(error \"broken\")" "(defvar rll-us-v 2)"))
    (romacs-live-tests--update fx)
    (romacs-live-tests--edit fx "lisp/rll-us.el" (romacs-live-tests--file "rll-us" "(defvar rll-us-v 3)"))
    (romacs-live-tests--update fx)
    (should (= (symbol-value 'rll-us-v) 2))))

(ert-deftest romacs-live-ledger-an-option-whose-setter-signals-is-unfinished ()
  (romacs-live-tests--with fx
      `(("lisp/rll-op.el" . ,(romacs-live-ledger-tests--option 1)))
    (load "rll-op" nil t)
    (set 'rll-op-v 1)
    (romacs-live-tests--edit fx "lisp/rll-op.el" (romacs-live-ledger-tests--option 2))
    (put 'rll-op-v 'rll-signal 'error)
    (dolist (_ '(once again))
      (let ((report (romacs-live-tests--update fx)))
        (should (eq (romacs-live--outcome report) 'unfinished))
        (should (eq (plist-get (car (plist-get (car (plist-get report :rows)) :values)) :option) 'rll-op-v))))
    (put 'rll-op-v 'rll-signal nil)
    (should (eq (romacs-live--outcome (romacs-live-tests--update fx)) 'done))
    (should (= (symbol-value 'rll-op-v) 2))))

(ert-deftest romacs-live-ledger-an-unset-option-refuses-another-text ()
  ;; A text over it could fail, and leave this one's functions unsaid.
  (romacs-live-tests--with fx
      `(("lisp/rll-op.el" . ,(romacs-live-ledger-tests--option 1)))
    (load "rll-op" nil t)
    (set 'rll-op-v 1)
    (romacs-live-tests--edit fx "lisp/rll-op.el" (romacs-live-ledger-tests--option 2))
    (put 'rll-op-v 'rll-signal 'error)
    (romacs-live-tests--update fx)
    (dolist (text (list (romacs-live-tests--file "rll-op" "(error \"broken\")") (romacs-live-ledger-tests--option 1)))
      (romacs-live-tests--edit fx "lisp/rll-op.el" text)
      (should (string-match-p "rll-op\\.el.*restart to finish" (romacs-live-summary (romacs-live-tests--update fx))))
      (should (eq (plist-get (romacs-live--entry "lisp/rll-op.el") :state) 'partial)))
    (put 'rll-op-v 'rll-signal nil)
    (romacs-live-tests--edit fx "lisp/rll-op.el" (romacs-live-ledger-tests--option 2))
    (should (eq (romacs-live--outcome (romacs-live-tests--update fx)) 'done))
    (should (= (symbol-value 'rll-op-v) 2))))

(ert-deftest romacs-live-ledger-a-value-set-during-the-load-stays ()
  (romacs-live-tests--with fx
      `(("lisp/rll-hk.el" . ,(romacs-live-tests--file "rll-hk" "(defcustom rll-hk-o 1 \"O.\" :type 'integer)" "(defvar rll-hk-v 1)")))
    (load "rll-hk" nil t)
    (romacs-live-tests--edit fx "lisp/rll-hk.el" (romacs-live-tests--file "rll-hk" "(defcustom rll-hk-o 2 \"O.\" :type 'integer)" "(defvar rll-hk-v 2)"))
    (let ((after-load-functions (list (lambda (file) (when (string-search "rll-hk" file) (set 'rll-hk-o 7) (set 'rll-hk-v 7))))))
      (romacs-live-tests--update fx))
    (should (equal (list (symbol-value 'rll-hk-o) (symbol-value 'rll-hk-v)) '(7 7)))))

(ert-deftest romacs-live-ledger-an-older-partial-entry-asks-for-a-restart ()
  ;; It has no `:applied', so which copy runs is not known.
  (romacs-live-tests--with fx
      `(("lisp/rll-un.el" . ,(romacs-live-ledger-tests--lib "rll-un" 1)))
    (require 'rll-un)
    (romacs-live-tests--edit fx "lisp/rll-un.el" (romacs-live-tests--file "rll-un" "(error \"broken\")"))
    (romacs-live-tests--update fx)
    (let ((entry (romacs-live--entry "lisp/rll-un.el"))) (cl-remf entry :applied))
    (romacs-live-tests--git (plist-get fx :src) "checkout" "--" "lisp")
    (dolist (_ '(once again))
      (should (string-match-p "rll-un\\.el.*restart to finish" (romacs-live-summary (romacs-live-tests--update fx)))))
    (should (eq (plist-get (romacs-live--entry "lisp/rll-un.el") :state) 'partial))))

(ert-deftest romacs-live-ledger-deleting-a-partial-file-ends-nothing ()
  ;; What its failed load left still runs.
  (romacs-live-tests--with fx
      `(("lisp/rll-dp.el" . ,(romacs-live-ledger-tests--lib "rll-dp" 1)))
    (require 'rll-dp)
    (romacs-live-tests--edit fx "lisp/rll-dp.el" (concat (romacs-live-ledger-tests--lib "rll-dp" 2) "(error \"broken\")\n"))
    (romacs-live-tests--update fx)
    (delete-file (expand-file-name "lisp/rll-dp.el" (plist-get fx :src)))
    (should (string-match-p "unfinished: lisp/rll-dp\\.el" (romacs-live-summary (romacs-live-tests--update fx))))))

;;;; The copies, before the loads

(defun romacs-live-ledger-tests--pair (name value)
  "An alist of path to text of two files, NAME-a and NAME-b which needs it,
each defining a function of its name and -f that returns VALUE."
  (let ((a (concat name "-a")) (b (concat name "-b")))
    `((,(format "lisp/%s.el" a) . ,(romacs-live-ledger-tests--lib a value))
      (,(format "lisp/%s.el" b) . ,(romacs-live-tests--file b (format "(require '%s)" a) (format "(defun %s-f () %s)" b value))))))

(defun romacs-live-ledger-tests--update-storing (fixture name check)
  "Load FIXTURE's pair NAME, change it from 1 to 2 and update, calling
CHECK before each copy is written; the report."
  (require (intern (concat name "-b")))
  (pcase-dolist (`(,path . ,text) (romacs-live-ledger-tests--pair name 2))
    (romacs-live-tests--edit fixture path text))
  (cl-letf* ((make (symbol-function 'make-temp-file))
             ((symbol-function 'make-temp-file) (lambda (&rest args) (funcall check) (apply make args))))
    (romacs-live-tests--update fixture)))

(ert-deftest romacs-live-ledger-every-copy-is-written-before-the-first-load ()
  ;; Another turn can run while a copy is written: it must not find one
  ;; file new and the other old.
  (romacs-live-tests--with fx (romacs-live-ledger-tests--pair "rll-cw" 1)
    (let ((seen nil))
      (romacs-live-ledger-tests--update-storing fx "rll-cw" (lambda () (push (funcall 'rll-cw-a-f) seen)))
      (should (equal seen '(1 1)))
      (should (equal (list (funcall 'rll-cw-a-f) (funcall 'rll-cw-b-f)) '(2 2))))))

(ert-deftest romacs-live-ledger-a-copy-that-cannot-be-written-loads-nothing ()
  (romacs-live-tests--with fx (romacs-live-ledger-tests--pair "rll-cn" 1)
    (let* ((written 0)
           (report (romacs-live-ledger-tests--update-storing
                    fx "rll-cn" (lambda () (when (= (cl-incf written) 2) (error "No space left"))))))
      (should (equal (plist-get report :stopped) "No space left"))
      (should (equal (list (funcall 'rll-cn-a-f) (funcall 'rll-cn-b-f)) '(1 1)))
      (should-not romacs-live-ledger))))

;;;; What an update still owes

(defmacro romacs-live-ledger-tests--with-user (fixture &rest body)
  "Run BODY with FIXTURE's rll-a, a macro file, its user rll-b, which made
its function with the macro as it loaded, and rll-c, all loaded."
  (declare (indent 1))
  `(romacs-live-tests--with ,fixture
       `(("lisp/rll-a.el" . ,(romacs-live-ledger-tests--macro 1))
         ("lisp/rll-b.el" . ,(romacs-live-tests--file "rll-b" "(require 'rll-a)" "(when (bound-and-true-p rll-b-fails) (error \"broken\"))"
                                                      "(rll-a-define rll-b-f)"))
         ("lisp/rll-c.el" . ,(romacs-live-ledger-tests--lib "rll-c" 1)))
     (unwind-protect
         (progn (dolist (library '(rll-b rll-c)) (require library))
                ,@body)
       (dolist (library '(rll-b rll-a rll-c)) (when (featurep library) (unload-feature library t))))))

(defun romacs-live-ledger-tests--macro (value)
  "The text of rll-a, whose macro defines a function giving VALUE."
  (romacs-live-tests--file "rll-a" (format "(defmacro rll-a-define (name) `(defun ,name () %d))" value)))

(defun romacs-live-ledger-tests--break (fixture)
  "Give FIXTURE's rll-c a text that fails, which stops an update there."
  (romacs-live-tests--edit fixture "lisp/rll-c.el" (romacs-live-tests--file "rll-c" "(error \"broken\")")))

(ert-deftest romacs-live-ledger-a-file-renamed-and-changed-asks-for-a-restart ()
  ;; The session has its feature: no `require' would load the new text.
  (romacs-live-ledger-tests--with-user fx
    (delete-file (expand-file-name "lisp/rll-a.el" (plist-get fx :src)))
    (romacs-live-tests--edit fx "lisp/rll-n.el" (romacs-live-ledger-tests--macro 2))
    (should (string-match-p "rll-a\\.el is gone.*restart to finish" (romacs-live-summary (romacs-live-tests--update fx))))
    (should (= (funcall 'rll-b-f) 1))))

(ert-deftest romacs-live-ledger-a-file-moved-as-it-is-refuses-nothing ()
  (romacs-live-ledger-tests--with-user fx
    (rename-file (expand-file-name "lisp/rll-a.el" (plist-get fx :src)) (expand-file-name "lisp/rll-n.el" (plist-get fx :src)))
    (romacs-live-tests--edit fx "lisp/rll-c.el" (romacs-live-ledger-tests--lib "rll-c" 2))
    (should-not (plist-get (romacs-live-tests--update fx) :refusals))
    (should (= (funcall 'rll-c-f) 2))))

(ert-deftest romacs-live-ledger-a-file-gone-with-its-requires-refuses-nothing ()
  (romacs-live-ledger-tests--with-user fx
    (delete-file (expand-file-name "lisp/rll-a.el" (plist-get fx :src)))
    (romacs-live-tests--edit fx "lisp/rll-b.el" (romacs-live-tests--file "rll-b" "(defun rll-b-f () 2)"))
    (should-not (plist-get (romacs-live-tests--update fx) :refusals))
    (should (= (funcall 'rll-b-f) 2))))

(ert-deftest romacs-live-ledger-a-stopped-update-owes-the-macros-users ()
  (romacs-live-ledger-tests--with-user fx
    (romacs-live-tests--edit fx "lisp/rll-a.el" (romacs-live-ledger-tests--macro 2))
    (romacs-live-ledger-tests--break fx)
    (should (equal (plist-get (romacs-live-tests--update fx) :failed) "lisp/rll-c.el"))
    (should (equal (plist-get romacs-live-ledger :owed) '("lisp/rll-b.el")))
    (with-temp-buffer
      (romacs-live--insert-ledger)
      (should (string-match-p "1 loaded · 1 partial · 1 owed" (buffer-string)))
      (should (string-match-p "owed +lisp/rll-b\\.el" (buffer-string))))
    (romacs-live-tests--edit fx "lisp/rll-c.el" (romacs-live-ledger-tests--lib "rll-c" 2))
    (let ((report (romacs-live-tests--update fx)))
      (should-not (plist-get report :failed))
      (should (eq (romacs-live-ledger-tests--action report "lisp/rll-b.el") 'dependent)))
    (should (= (funcall 'rll-b-f) 2))
    (should-not (plist-get romacs-live-ledger :owed))
    (should-not (plist-get (romacs-live-tests--update fx) :rows))))

(ert-deftest romacs-live-ledger-the-build-alone-may-owe-a-load ()
  ;; Back at the build but for the user: no live file, and still a mark.
  (romacs-live-ledger-tests--with-user fx
    (romacs-live-tests--edit fx "lisp/rll-a.el" (romacs-live-ledger-tests--macro 2))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rll-b-f) 2))
    (romacs-live-tests--git (plist-get fx :src) "checkout" "--" "lisp")
    (defvar rll-b-fails)
    (let ((rll-b-fails t))
      (should (equal (plist-get (romacs-live-tests--update fx) :failed) "lisp/rll-b.el")))
    (should-not (plist-get romacs-live-ledger :entries))
    (should (string-match-p "Δ1!" romacs-live-mode-line))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rll-b-f) 1))
    (should-not romacs-live-ledger)
    (should-not romacs-live-mode-line)))

(ert-deftest romacs-live-ledger-an-unloaded-file-owes-nothing ()
  (romacs-live-ledger-tests--with-user fx
    (romacs-live-tests--edit fx "lisp/rll-a.el" (romacs-live-ledger-tests--macro 2))
    (romacs-live-ledger-tests--break fx)
    (romacs-live-tests--update fx)
    (unload-feature 'rll-b t)
    (romacs-live-tests--git (plist-get fx :src) "checkout" "--" "lisp")
    (romacs-live-tests--update fx)
    (should-not romacs-live-ledger)
    (should-not (fboundp 'rll-b-f))))

(ert-deftest romacs-live-ledger-a-debt-waits-for-its-macro-to-load-whole ()
  (romacs-live-ledger-tests--with-user fx
    (let* ((src (plist-get fx :src))
           (other (list :kind 'files :files (list (expand-file-name "lisp/rll-c.el" src)))))
      (romacs-live-tests--edit fx "lisp/rll-a.el" (concat (romacs-live-ledger-tests--macro 2) "(error \"broken\")\n"))
      (romacs-live-tests--update fx)
      (romacs-live-tests--edit fx "lisp/rll-c.el" (romacs-live-ledger-tests--lib "rll-c" 2))
      (let (report)
        (dolist (_ '(loads nothing-new))
          (romacs-live-start other (lambda (r) (setq report r)))
          (should (= (funcall 'rll-b-f) 1))
          (should (equal (plist-get romacs-live-ledger :owed) '("lisp/rll-b.el")))
          (should (string-match-p "unfinished: .*rll-b\\.el" (romacs-live-summary report)))))
      ;; First loaded now, a user is owed nothing yet, and has the macro's half.
      (unload-feature 'rll-b t)
      (romacs-live-start other #'ignore)
      (should-not (plist-get romacs-live-ledger :owed))
      (require 'rll-b)
      (should (= (funcall 'rll-b-f) 2))
      (romacs-live-tests--git src "checkout" "--" "lisp")
      (romacs-live-tests--update fx)
      (should (= (funcall 'rll-b-f) 1))
      (should-not romacs-live-ledger))))

(ert-deftest romacs-live-ledger-a-user-loaded-while-the-update-waits-loads-again ()
  (romacs-live-tests--with fx
      `(("lisp/rll-a.el" . ,(romacs-live-tests--file "rll-a" "(defvar rll-a-map (make-sparse-keymap))"
                                                     "(defmacro rll-a-define (name) `(defun ,name () 1))"))
        ("lisp/rll-b.el" . ,(romacs-live-tests--file "rll-b" "(require 'rll-a)" "(rll-a-define rll-b-f)")))
    (unwind-protect
        (progn
          (require 'rll-a)
          (romacs-live-tests--edit fx "lisp/rll-a.el"
                                   (romacs-live-tests--file "rll-a" "(defvar rll-a-map (make-sparse-keymap))"
                                                            "(defmacro rll-a-define (name) `(defun ,name () 2))"))
          (let ((romacs-live-keymap-defaults-function
                 (lambda (_files _library _variables callback) (require 'rll-b) (funcall callback nil))))
            (romacs-live-tests--update fx))
          (should (= (funcall 'rll-b-f) 2)))
      (dolist (library '(rll-b rll-a)) (when (featurep library) (unload-feature library t))))))

(ert-deftest romacs-live-ledger-a-file-another-one-loads-is-the-new-one ()
  ;; a's `require' is not seen in its text, and z uses m, which loads after a.
  (romacs-live-tests--with fx
      `(("lisp/rll-a.el" . ,(romacs-live-tests--file "rll-a"))
        ("lisp/rll-m.el" . ,(romacs-live-tests--file "rll-m" "(defmacro rll-m-value () 1)"))
        ("lisp/rll-z.el" . ,(romacs-live-tests--file "rll-z" "(require 'rll-m)" "(defvar rll-z-text 1)" "(defvar rll-z-macro)" "(setq rll-z-macro (rll-m-value))")))
    (unwind-protect
        (progn
          (dolist (library '(rll-a rll-m)) (load (symbol-name library) nil t))
          (romacs-live-tests--edit fx "lisp/rll-a.el" (romacs-live-tests--file "rll-a" "(when t (require 'rll-z))"))
          (romacs-live-tests--edit fx "lisp/rll-m.el" (romacs-live-tests--file "rll-m" "(defmacro rll-m-value () 2)"))
          (romacs-live-tests--edit fx "lisp/rll-z.el" (romacs-live-tests--file "rll-z" "(require 'rll-m)" "(defvar rll-z-text 2)" "(defvar rll-z-macro)" "(setq rll-z-macro (rll-m-value))"))
          (should (eq (romacs-live--outcome (romacs-live-tests--update fx)) 'unfinished))
          (should (= (symbol-value 'rll-z-text) 2))
          (romacs-live-tests--update fx)
          (should (= (symbol-value 'rll-z-macro) 2))
          (should (eq (romacs-live--outcome (romacs-live-tests--update fx)) 'current)))
      (dolist (library '(rll-z rll-m rll-a)) (when (featurep library) (unload-feature library t))))))

(provide 'romacs-live-ledger-tests)
;;; romacs-live-ledger-tests.el ends here
