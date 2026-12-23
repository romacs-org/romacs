;;; romacs-list-rows-print.el --- A source's rows as a list's lines  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The lines of a list of a source's rows (romacs-list-rows.el): its columns
;; fitted to a width, and a page of rows inserted.  Rows print natively
;; (`romacs-insert-rows'); a row that takes Lisp prints in Lisp, the same.

;;; Code:

(require 'cl-lib)
(require 'romacs-list)
(require 'romacs-rows)
(require 'romacs-truncate)

(defconst romacs-list-rows--widest 10000 "The most columns a column fills.")

(defvar-local romacs-list-rows-columns nil
  "The list's columns: each (NAME CELL WIDTH . PROPS).  CELL is the index
in a row of the column's cell: a string, an integer or nil.  WIDTH is its
columns, or `fill' for what the others leave, or nil, the last, for as many as
it takes.  PROPS are :align, `right' or `left', and :face.")

(defvar-local romacs-list-rows--source nil "The source whose rows the list shows.")
(defvar-local romacs-list-rows--printed nil "The columns as `romacs-insert-rows' takes them.")

(defun romacs-list-rows--spec (columns width)
  "COLUMNS, WIDTH in all, as `romacs-insert-rows' takes them."
  (let* ((fixed (mapcar (lambda (c) (and (not (eq (nth 2 c) 'fill)) (nth 2 c) (min romacs-list-rows--widest (nth 2 c)))) columns))
         (rest (max 8 (- width (apply #'+ (delq nil (copy-sequence fixed))) (1- (length columns))))))
    (vconcat (cl-mapcar (lambda (column w)
                          (let ((props (nthcdr 3 column)))
                            (vector (nth 1 column) (if (eq (nth 2 column) 'fill) rest w) (plist-get props :align)
                                    (and (plist-get props :face) (list 'face (plist-get props :face))))))
                        columns fixed))))

(defun romacs-list-rows--properties ()
  "The properties of a row's whole line, as `romacs-insert-rows' takes them."
  `((romacs-list-id . ,(romacs-rows-source-id romacs-list-rows--source)) (romacs-list-row . t)))

(defun romacs-list-rows--cell (text width align face)
  "TEXT in WIDTH columns as `romacs-insert-rows' prints a cell."
  (let* ((text (string-replace "\n" " " (string-replace "\t" " " (cond ((stringp text) text) ((null text) "") (t (format "%s" text))))))
         (text (copy-sequence text)))
    ;; What has no width of its own.
    (remove-text-properties 0 (length text) '(composition nil) text)
    (when (and width (> (string-width text) width)) (setq text (romacs-truncate text width)))
    (let ((pad (make-string (max 0 (- (or width 0) (string-width text))) ?\s)))
      (when face (put-text-property 0 (length text) 'face face text))
      (if (eq align 'right) (concat pad text) (concat text pad)))))

(defun romacs-list-rows--line (row)
  "ROW's line, in Lisp: what `romacs-insert-rows' would insert.  A row that
cannot be printed says why."
  (let ((id (romacs-rows-id romacs-list-rows--source row)))
    (propertize
     (concat (condition-case err
                 (mapconcat (pcase-lambda (`[,cell ,width ,align ,props])
                              (romacs-list-rows--cell (elt row cell) width align (cadr props)))
                            romacs-list-rows--printed " ")
               (error (string-replace "\n" " " (format "%S: %s" id (error-message-string err)))))
             "\n")
     'romacs-list-id id 'romacs-list-row row)))

(defun romacs-list-rows--insert (page &optional before)
  "Insert PAGE's rows at point, BEFORE the markers there or after: all of
them or, on an error or a quit, none.  Once all are, quits are inhibited in
the caller's binding of `inhibit-quit', for it to note what came."
  (let* ((rows (plist-get page :rows)) (at (or (plist-get page :start) 0))
         (end (if (plist-get page :n) (+ at (plist-get page :n)) (length rows)))
         (from (point)) (done nil))
    ;; A list's, no more than these: all of what is passed is read.
    (when (listp rows) (setq rows (take (- end at) (nthcdr at rows)) end (- end at) at 0))
    (unwind-protect
        (progn
          (romacs-list-insert-rows rows romacs-list-rows--printed (romacs-list-rows--properties)
                                   (lambda (row)
                                     (funcall (if before #'insert-before-markers #'insert) (romacs-list-rows--line row)))
                                   at (- end at) (truncate-string-ellipsis) before)
          (setq inhibit-quit t done t))
      (unless done (delete-region from (point))))))

(defun romacs-list-rows--size (page)
  "How many rows PAGE has."
  (or (plist-get page :n) (length (plist-get page :rows))))

(defun romacs-list-rows--end (page last)
  "(ID . KEY) of PAGE's first row, or its LAST; ID nil for a page of none."
  (let ((size (romacs-list-rows--size page)))
    (cons (and (> size 0)
               (romacs-rows-id romacs-list-rows--source
                               (elt (plist-get page :rows) (+ (or (plist-get page :start) 0) (if last (1- size) 0)))))
          (plist-get page (if last :last :first)))))

(provide 'romacs-list-rows-print)
;;; romacs-list-rows-print.el ends here
