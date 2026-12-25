;;; romacs-lint-own.el --- Rules for Romacs's own Lisp  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What Romacs asks of its own files and not of a package:
;;
;;   - no test for a primitive that every host of this tree has;
;;   - no `declare-function' for a library the file has loaded by then;
;;   - the XDG base directories are read in xdg.el, which knows that an empty
;;     or relative value counts as unset;
;;   - a predicate, whose name ends in -p, writes nothing.
;;
;; A memo is the one thing a predicate may write.  `with-memoization' says so
;; itself.  Any other is declared in the comment above the predicate, by the
;; variable that holds it, and covers that one:
;;
;;   ;; SMELL(impure-predicate): romacs-demo--last, the answer for the last frame
;;   (defun romacs-demo-shown-p (frame)

;;; Code:
(require 'cl-lib)
(let ((file (and load-file-name (expand-file-name "romacs-lint-modules.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-modules (and file (file-exists-p file) file)))
(let ((file (and load-file-name (expand-file-name "romacs-lint-writes.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-writes (and file (file-exists-p file) file)))

;;;; Declarations

(defun romacs-lint-own--loads (form)
  "The libraries top-level FORM has loaded when the file runs, by name.
Not one that may be missing, nor one only a compiler loads."
  (pcase form
    (`(,(or 'progn 'eval-and-compile) . ,(and body (pred proper-list-p)))
     (mapcan #'romacs-lint-own--loads body))
    ((or `(require (quote ,feature)) `(require (quote ,feature) ,_) `(require (quote ,feature) ,_ nil))
     (list (symbol-name feature)))))

(defun romacs-lint-own--declaration (form loaded)
  "What is wrong with FORM when it declares a function of a LOADED library."
  (pcase form
    (`(declare-function ,function ,(and file (pred stringp)) . ,_)
     (let ((library (file-name-base file)))
       (and (not (string-suffix-p ".rs" file)) (member library loaded)
            (format "`declare-function' of `%s' says nothing: the file requires `%s' as it loads; fix: drop the declaration"
                    function library))))))

;;;; The environment

(defun romacs-lint-own--environment (form)
  "What is wrong with FORM when it reads an XDG base directory itself.
The first files of the bootstrap have only `getenv-internal', and no xdg.el.
XDG_RUNTIME_DIR is left out: a native peer that reads it must find the same
sockets, and several take any value."
  (pcase form
    (`(getenv ,(and name (pred stringp)
                    (rx bos "XDG_" (or (seq (or "CONFIG" "CACHE" "DATA" "STATE") "_HOME")
                                       (seq (or "CONFIG" "DATA") "_DIRS"))
                        eos))
              . ,_)
     (format "reads $%s itself, and an empty or relative value counts as unset; fix: require `xdg' and call `%s'"
             name (string-replace "_" "-" (downcase name))))))

;;;; Predicates

(defun romacs-lint-own--predicate (form)
  "The name of the predicate top-level FORM defines, or nil."
  (pcase form
    (`(,(or 'defun 'cl-defun 'defsubst 'cl-defsubst 'cl-defmethod 'define-inline) ,(and name (pred symbolp)) . ,_)
     (and (string-suffix-p "-p" (symbol-name name)) name))))

(defun romacs-lint-own--parameters (form)
  "The names the definition FORM gives its arguments."
  (cl-loop for argument in (cl-find-if #'listp (cddr form))
           for name = (or (car-safe argument) argument)
           unless (memq name '(&optional &rest &key &aux)) collect name))

(defun romacs-lint-own--state (form)
  "The variables predicate FORM writes that outlive its call, each once.
Those are the special ones, and an argument whose value it changes.  One it
assigns anywhere may hold a value of its own by then, and is left out."
  (let ((parameters (romacs-lint-own--parameters form)) writes)
    (romacs-lint-writes-each
     (cddr form) (lambda (name _call changed) (cl-pushnew (cons name changed) writes :test #'equal)))
    (delete-dups
     (cl-loop for (name . changed) in (reverse writes)
              when (if (memq name parameters)
                       (and changed (not (member (list name) writes)))
                     (special-variable-p name))
              collect name))))

(defun romacs-lint-own--memos (predicate text)
  "The variables the comment above PREDICATE in TEXT declares to be its memos."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (when (re-search-forward (rx-to-string `(seq bol "(" (+ (any alpha "-")) (+ blank) ,(symbol-name predicate) symbol-end)) nil t)
      (let ((end (match-beginning 0)))
        (goto-char end)
        (while (and (zerop (forward-line -1)) (looking-at-p ";")))
        (cl-loop while (re-search-forward (rx "SMELL(impure-predicate): " (group (+ (not (any space ",.:;"))))) end t)
                 collect (intern (match-string 1)))))))

(defun romacs-lint-own--impure (form text)
  "What is wrong with top-level FORM of TEXT when it is a predicate that writes."
  (when-let* ((predicate (romacs-lint-own--predicate form))
              (written (romacs-lint-own--state form)))
    (cl-loop for name in (cl-set-difference written (romacs-lint-own--memos predicate text))
             collect (format "in %s: a predicate writes `%s'; fix: return the answer and let the caller write, or rename it for what it does; for a memo use `with-memoization', or put `SMELL(impure-predicate): %s, REASON' in the comment above it"
                             predicate name name))))

;;;; One file

(defun romacs-lint-own--guards (guards root)
  "Hints for those GUARDS of a primitive all hosts of ROOT have.
Each is (LINE WHERE FORM), WHERE naming the definition it is in."
  (let ((lasting (and guards (romacs-lint-guard-lasting
                              (delete-dups (mapcar (lambda (guard) (romacs-lint-guard-tested (nth 2 guard))) guards)) root))))
    (cl-loop for (line where form) in guards
             when (memq (romacs-lint-guard-tested form) lasting)
             collect (list line 'hint
                           (format "%s`%S' is always true: every host that may run this tree has the primitive; fix: drop the test and the code it rules out"
                                   where form)))))

(defun romacs-lint-own-findings (forms text root)
  "What FORMS, those of TEXT as (LINE . FORM), do that Romacs's own Lisp may not.
ROOT is the tree they are in.  Each finding is (LINE LEVEL WHAT)."
  (let ((loaded (mapcan (lambda (entry) (romacs-lint-own--loads (cdr entry))) forms))
        findings guards)
    (pcase-dolist (`(,line . ,form) (romacs-lint-modules-flatten forms))
      (let ((where (romacs-lint-modules--naming "in %s: " (romacs-lint-modules--form-name form))))
        (romacs-lint-modules-each-call
         form (lambda (call)
                (when (romacs-lint-guard-tested call) (push (list line where call) guards))
                (when-let* ((what (or (romacs-lint-own--declaration call loaded) (romacs-lint-own--environment call))))
                  (push (list line 'warning (concat where what)) findings)))))
      (dolist (what (romacs-lint-own--impure form text)) (push (list line 'warning what) findings)))
    (append (nreverse findings) (romacs-lint-own--guards (nreverse guards) root))))

(provide 'romacs-lint-own)
;;; romacs-lint-own.el ends here
