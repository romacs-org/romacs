;;; romacs-lint-place.el --- Where a draft's calls are in its text  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The linter walks plain forms, which do not know where they were read.
;; This reads the same forms and keeps beside them, for each cons, the
;; place of the name it starts with: a call's function, or a
;; function-quoted name.

;;; Code:

(defun romacs-lint-place--note (form plain places)
  "Put in PLACES where PLAIN, read as the positioned cons FORM, has its name.
That is its first element, or its second under a reader prefix, whose own
symbol has no place."
  (let ((name (if (bare-symbol-p (car form)) (car-safe (cdr form)) (car form))))
    (when (symbol-with-pos-p name)
      (let ((beg (symbol-with-pos-pos name)))
        (puthash plain (cons beg (+ beg (length (symbol-name (bare-symbol name))))) places)))))

(defun romacs-lint-place--plain (form places)
  "FORM without its symbols' positions, noting in PLACES where its conses are."
  (cond
   ((symbol-with-pos-p form) (bare-symbol form))
   ((consp form)
    (let* ((first (list nil)) (last first))
      (romacs-lint-place--note form first places)
      (setcar first (romacs-lint-place--plain (car form) places))
      (while (consp (setq form (cdr form)))
        (setq last (setcdr last (list (romacs-lint-place--plain (car form) places)))))
      (when form (setcdr last (romacs-lint-place--plain form places)))
      first))
   ((or (vectorp form) (recordp form)) (byte-run-strip-symbol-positions form))
   (t form)))

(defun romacs-lint-place-reader (places)
  "A `read' that notes in the `eq' hash table PLACES where each cons's name is.
A place is (BEG . END), positions in the buffer read."
  (lambda (stream) (romacs-lint-place--plain (read-positioning-symbols stream) places)))

(provide 'romacs-lint-place)
;;; romacs-lint-place.el ends here
