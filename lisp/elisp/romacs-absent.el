;;; romacs-absent.el --- Functions Romacs leaves out by design -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A few of GNU's functions have no place in Romacs: it runs no bytecode,
;; compiles Lisp without GNU's native compiler and has no text terminals.  Each is defined here to signal
;; `romacs-absent-by-design', naming the choice and what to use instead,
;; rather than leaving a `void-function' that reads as a bug.  The
;; condition's parent is `void-function', so a handler of that still
;; catches it.  No Lisp of the tree guards on these names with `fboundp'.
;;
;; `romacs-absent-functions' is the one table: each stub's message, its
;; `romacs-lint-hint' and the agents' error diagnosis
;; (romacs-agent-diagnose.el) read it.

;;; Code:

(define-error 'romacs-absent-by-design "Absent from Romacs by design" 'void-function)

(defconst romacs-absent-functions
  '((make-byte-code
     . "Romacs runs no bytecode: every function is compiled from source when \
it is defined, so a function is a `lambda' or `defun' (or \
`make-interpreted-closure'), and `byte-compile' of one returns it")
    (native-compile
     . "Romacs has no native compiler to call: every function is compiled \
from source when it is defined, and `native-comp-available-p' says nil, so \
callers that ask it first skip this")
    (native-compile-async
     . "Romacs has no native compiler to call: it compiles what it loads, and \
`native-comp-available-p' says nil, so callers that ask it first skip this")
    (make-terminal-frame
     . "Romacs has no text terminals (GUI and --batch only): `make-frame' \
makes a frame on the window system; a batch session has none to make"))
  "Functions Romacs leaves out by design: (FUNCTION . WHY-AND-INSTEAD).")

(defun romacs-absent--signal (function)
  "Signal `romacs-absent-by-design' for FUNCTION, with what to use instead."
  (signal 'romacs-absent-by-design (list function (alist-get function romacs-absent-functions))))

(defun make-byte-code (_arglist _byte-code _constants _depth &optional _docstring _interactive-spec &rest _elements)
  "Absent from Romacs by design: there is no bytecode.
Romacs compiles every function from source when it is defined, so a
function is a `lambda' or `defun', or `make-interpreted-closure' from
parts; `byte-compile' of a function returns it.  Signals
`romacs-absent-by-design', a `void-function'."
  (romacs-absent--signal 'make-byte-code))

(defun native-compile (_function-or-file &optional _output)
  "Absent from Romacs by design: there is no native compiler to call.
Romacs compiles every function from source when it is defined, and
`native-comp-available-p' returns nil.  Signals
`romacs-absent-by-design', a `void-function'."
  (romacs-absent--signal 'native-compile))

(defun native-compile-async (_files &optional _recursively _load _selector)
  "Absent from Romacs by design: there is no native compiler to call.
Romacs compiles every function from source when it is defined, and
`native-comp-available-p' returns nil.  Signals
`romacs-absent-by-design', a `void-function'."
  (romacs-absent--signal 'native-compile-async))

;; GNU's native compiler reads these as promises about FORM's type; code
;; written for it still runs.
(defalias 'comp-hint-fixnum #'identity
  "Return the argument, which the caller promises is a fixnum.")
(defalias 'comp-hint-cons #'identity
  "Return the argument, which the caller promises is a cons.")

;; Generated files, package autoloads among them, set it for GNU's compiler.
(put 'no-native-compile 'safe-local-variable #'booleanp)

(defun make-terminal-frame (_parameters)
  "Absent from Romacs by design: there are no text terminals.
Romacs runs on a window system or in --batch, so `make-frame' makes a
frame on the window system and a batch session has none to make.
Signals `romacs-absent-by-design', a `void-function'."
  (romacs-absent--signal 'make-terminal-frame))

(dolist (entry romacs-absent-functions)
  (put (car entry) 'romacs-lint-hint (concat "absent by design, it signals: " (cdr entry))))

(provide 'romacs-absent)
;;; romacs-absent.el ends here
