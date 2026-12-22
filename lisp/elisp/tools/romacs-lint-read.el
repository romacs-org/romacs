;;; romacs-lint-read.el --- Read Lisp to check, and where its calls are  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The linter walks plain forms, which do not know where they were read.
;; `romacs-lint-read-placed' reads the same forms and keeps beside them,
;; for each cons, the place of the name it starts with: a call's function,
;; or a function-quoted name.
;;
;; Text being typed is rarely whole.  A form that does not read can hide
;; only itself: reading goes on after it, at the next line that starts one.

;;; Code:

;;;; Forms

(defconst romacs-lint-read--broken-limit 10
  "How many forms may fail to read before a text is given up.
Each unclosed one is read to the end of the text.")

(defconst romacs-lint-read--resume "^(\\(?:\\(?:cl-\\|ert-\\)?def\\(?:un\\|macro\\|subst\\|alias\\|var\\|const\\|custom\\|face\\|group\\|ine-\\|struct\\|class\\|type\\|generic\\|method\\|test\\)[^][ \t\n()\"';]*\\|require\\|provide\\)[ \t\n]"
  "Where a text goes on after a form that does not end.
Any other paren at the start of a line may be prose in a docstring.")

(defun romacs-lint-read-next-name (text start)
  "The name the form defines at which TEXT, unclosed from START, goes on.
Nil when there is no such form, or its name is no plain one."
  (let* ((case-fold-search nil)
         (at (and (string-match romacs-lint-read--resume text start) (match-end 0))))
    (and at (eq at (string-match "[ \t\n]*'?\\(\\(?:\\sw\\|\\s_\\)+\\)" text at))
         (match-string 1 text))))

(defun romacs-lint-read--next-form ()
  "Move to the next top-level form; nil when there is none."
  (while (progn (skip-chars-forward " \t\n\f\r") (eq (char-after) ?\;)) (forward-line))
  (not (eobp)))

(defun romacs-lint-read (text &optional reader on-error resume)
  "TEXT's top-level forms as (FORMS . ERROR): each form (LINE . FORM), ERROR
what the first form that READER, default `read', cannot read is, or nil.
Call ON-ERROR with that form's line, position and ERROR; if it returns
nil, a later form that does not read counts instead.  Reading ends
there, or with RESUME goes on at the next line that starts a form, a
definition if ERROR is that the text ends inside this one."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (let ((broken 0) forms problem final)
      (while (romacs-lint-read--next-form)
        (let ((start (point)) (line (line-number-at-pos)))
          (condition-case err
              (push (cons line (funcall (or reader #'read) (current-buffer))) forms)
            (error
             (unless final
               (setq problem (format "the form at line %d: %s" line
                                     (if (eq (car err) 'end-of-file) "the file ends inside it"
                                       (error-message-string err)))
                     final (or (null on-error) (funcall on-error line start problem))))
             (goto-char (1+ start))
             (if (and resume (< (setq broken (1+ broken)) romacs-lint-read--broken-limit)
                      (re-search-forward (if (eq (car err) 'end-of-file) romacs-lint-read--resume "^(") nil t))
                 (goto-char (match-beginning 0))
               (goto-char (point-max)))))))
      (cons (nreverse forms) problem))))

;;;; Places

(defun romacs-lint-read--note (form plain places)
  "Put in PLACES where PLAIN, read as the positioned cons FORM, has its name.
That is its first element, or its second under a reader prefix, whose own
symbol has no place."
  (let ((name (if (bare-symbol-p (car form)) (car-safe (cdr form)) (car form))))
    (when (symbol-with-pos-p name)
      (let ((beg (symbol-with-pos-pos name)))
        (puthash plain (cons beg (+ beg (length (symbol-name (bare-symbol name))))) places)))))

(defun romacs-lint-read--plain (form places)
  "FORM without its symbols' positions, noting in PLACES where its conses are."
  (cond
   ((symbol-with-pos-p form) (bare-symbol form))
   ((consp form)
    (let* ((first (list nil)) (last first))
      (romacs-lint-read--note form first places)
      (setcar first (romacs-lint-read--plain (car form) places))
      (while (consp (setq form (cdr form)))
        (setq last (setcdr last (list (romacs-lint-read--plain (car form) places)))))
      (when form (setcdr last (romacs-lint-read--plain form places)))
      first))
   ((or (vectorp form) (recordp form)) (byte-run-strip-symbol-positions form))
   (t form)))

(defun romacs-lint-read-placed (places)
  "A `read' that notes in the `eq' hash table PLACES where each cons's name is.
A place is (BEG . END), positions in the buffer read."
  (lambda (stream) (romacs-lint-read--plain (read-positioning-symbols stream) places)))

(provide 'romacs-lint-read)
;;; romacs-lint-read.el ends here
