;;; elec-pair-balance.el --- What a delimiter near point is balanced with  -*- lexical-binding:t -*-

;; Copyright (C) 2013-2026 Free Software Foundation, Inc.

;; Author: João Távora <joaotavora@gmail.com>

;; This file is part of Romacs.

;; Romacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; Romacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with Romacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;;  The questions `electric-pair-mode' asks of the text round point before
;;  it pairs or skips a delimiter: which lists enclose point, whether they
;;  are matched, and whether a string is left open.

;;; Code:

(defvar electric-pair-text-syntax-table prog-mode-syntax-table
  "Syntax table used when pairing inside comments and strings.

`electric-pair-mode' considers this syntax table only when point is
within text marked as a comment or enclosed within quotes.  If lookup
fails here, `electric-pair-text-pairs' will be considered.")

(defmacro electric-pair--with-syntax (string-or-comment &rest body)
  "Run BODY with appropriate syntax table active.
STRING-OR-COMMENT is the start position of the string/comment
in which we are, if applicable.
Uses the `text-mode' syntax table if within a string or a comment."
  (declare (debug t) (indent 1))
  `(electric-pair--with-syntax-1 ,string-or-comment (lambda () ,@body)))

(defun electric-pair--with-syntax-1 (string-or-comment body-fun)
  (if (not string-or-comment)
      (funcall body-fun)
    ;; Here we assume that the `syntax-ppss' cache has already been filled
    ;; past `string-or-comment' with data corresponding to the "normal" syntax
    ;; (this should be the case because STRING-OR-COMMENT was returned
    ;; in the `nth 8' of `syntax-ppss').
    ;; Maybe we should narrow-to-region so that `syntax-ppss' uses the narrow
    ;; cache?
    (syntax-ppss-flush-cache string-or-comment)
    (let ((syntax-propertize-function nil))
       (unwind-protect
           (with-syntax-table electric-pair-text-syntax-table
             (funcall body-fun))
         (syntax-ppss-flush-cache string-or-comment)))))

(defun electric-pair--syntax-ppss (&optional pos where)
  "Like `syntax-ppss', but maybe fall back to `parse-partial-sexp'.

WHERE is a list defaulting to \\='(string comment) and indicates
when to fall back to `parse-partial-sexp'."
  (let* ((pos (or pos (point)))
         (where (or where '(string comment)))
         (quick-ppss (syntax-ppss pos))
         (in-string (and (nth 3 quick-ppss) (memq 'string where)))
         (in-comment (and (nth 4 quick-ppss) (memq 'comment where)))
         (s-or-c-start (cond (in-string
                              (1+ (nth 8 quick-ppss)))
                             (in-comment
                              (goto-char (nth 8 quick-ppss))
                              (forward-comment (- (point-max)))
                              (skip-syntax-forward " >!")
                              (point)))))
    (if s-or-c-start
        (electric-pair--with-syntax s-or-c-start
          (parse-partial-sexp s-or-c-start pos))
      ;; HACK! cc-mode apparently has some `syntax-ppss' bugs
      (if (memq major-mode '(c-mode c++ mode))
          (parse-partial-sexp (point-min) pos)
        quick-ppss))))

;; `scan-sexps' finds each list enclosing point by reading back to its
;; opener, and that none is left by reading back to the beginning of the
;; buffer.  That last question a parse up to point answers too.
(defvar-local electric-pair--scan-table nil
  "The syntax table last scanned under, consed to what the scan read of it.
That is a child of it in which every multibyte character is a symbol
constituent, as `multibyte-syntax-as-symbol' has it.")

(defun electric-pair--scan-table ()
  "Return the syntax table that `scan-sexps' reads multibyte characters by."
  (unless (eq (car electric-pair--scan-table) (syntax-table))
    (let ((table (make-syntax-table (syntax-table))))
      (set-char-table-range table (cons 128 (max-char)) '(3))
      (setq electric-pair--scan-table (cons (syntax-table) table))))
  (cdr electric-pair--scan-table))

(defun electric-pair--scan-state ()
  "Return the parse state at point of the text as `scan-sexps' reads it.
That is under the syntax table in use, not `syntax-ppss-table', and by
the `syntax-table' properties there are: a backward scan sets none."
  (with-syntax-table (if (and multibyte-syntax-as-symbol
                              (/= (position-bytes (point)) (point)))
                         (electric-pair--scan-table)
                       (syntax-table))
    (let ((syntax-propertize--done most-positive-fixnum))
      (save-excursion (parse-partial-sexp (point-min) (point))))))

(defun electric-pair--scans-alike-p ()
  "Return non-nil if scans and parses read this buffer's code in one way."
  (and (not (buffer-narrowed-p))
       parse-sexp-ignore-comments
       ;; See `electric-pair--syntax-ppss'.
       (not (bound-and-true-p c-buffer-is-cc-mode))
       ;; Whoever changed the scan is asked what encloses point.
       (subrp (symbol-function 'scan-sexps))))

(defun electric-pair--open-lists ()
  "Return where the lists that enclose point seem to be, innermost first.
If nothing is known of them, return t."
  (if (and (electric-pair--scans-alike-p)
           (>= syntax-propertize--done (point)))
      (let ((syntax-propertize--done most-positive-fixnum))
        (reverse (nth 9 (save-excursion (syntax-ppss)))))
    t))

(defun electric-pair--outermost-p ()
  "Return non-nil if scanning back from point would find no list open."
  (let ((state (electric-pair--scan-state)))
    (and (not (nth 8 state))
         (not (nth 5 state))
         ;; However many closers had no opener, and however many open
         ;; lists the parse kept.
         (= (nth 0 state) (nth 6 state)))))

(defconst electric-pair--near 2000
  "How many characters after point tell what a typed delimiter pairs with.
All the text after point tells no better, since quotes and apostrophes past
a string left open turn it inside out, and a mode may take a second to parse
a megabyte.  2,000 are more than a screenful and cost any mode under a frame.")

(defun electric-pair--near-end (pos)
  "Return a line end near after POS, the text up to it propertized."
  (save-excursion
    (goto-char (min (+ pos electric-pair--near) (point-max)))
    (skip-chars-forward "^\n" (+ (point) electric-pair--near))
    (syntax-propertize (point))
    (point)))

(defun electric-pair--scan-near (end)
  "Scan the lists after point as if the buffer ended at END.
The text up to there is propertized, so nothing the buffer keeps of its
syntax is made while it is narrowed."
  (save-restriction
    (narrow-to-region (point-min) end)
    (scan-sexps (point) (point-max))))

;; Balancing means controlling pairing and skipping of delimiters
;; so that, if possible, the buffer ends up at least as balanced as
;; before, if not more.  The algorithm is slightly complex because
;; some situations like "()))" need pairing to occur at the end but
;; not at the beginning.  Balancing should also happen independently
;; for different types of delimiter, so that having your {}'s
;; unbalanced doesn't keep `electric-pair-mode' from balancing your
;; ()'s and your []'s.
(defun electric-pair--balance-info (direction string-or-comment)
  "Examine lists forward or backward according to DIRECTION's sign.
Forward, that is the text near point; a closer further on is not known.

STRING-OR-COMMENT is the position of the start of the comment/string
in which we are, if applicable.

Return a cons of two descriptions (MATCHED-P . PAIR) for the
innermost and outermost lists that enclose point.  The outermost
list enclosing point is either the first top-level or first
mismatched list found by listing up.

If the outermost list is matched, don't rely on its PAIR.
If point is not enclosed by any lists, return ((t) . (t))."
  (let* (innermost
         outermost
         ;; The lists that seem to enclose point still, or t while only
         ;; `scan-sexps' tells.
         (open-lists (if (or (> direction 0) string-or-comment)
                         t
                       (electric-pair--open-lists)))
         (near-end (when (> direction 0) (electric-pair--near-end (point))))
         (at-top-level-or-equivalent-fn
          ;; Called when `scan-sexps' ran perfectly, when it found
          ;; a parenthesis pointing in the direction of travel.
          ;; Also when travel started inside a comment and exited it.
          (lambda ()
            (setq outermost (list t))
            (unless innermost
              (setq innermost (list t)))))
         (ended-prematurely-fn
          ;; Called when `scan-sexps' crashed against a parenthesis
          ;; pointing opposite the direction of travel.  After
          ;; traversing that character, the idea is to travel one sexp
          ;; in the opposite direction looking for a matching
          ;; delimiter.
          (lambda ()
            (let* ((pos (point))
                   (matched
                    (save-excursion
                      (cond ((< direction 0)
                             (condition-case nil
                                 (eq (char-after pos)
                                     (electric-pair--with-syntax
                                         string-or-comment
                                       (matching-paren
                                        (char-before
                                         (scan-sexps (point) 1)))))
                               (scan-error nil)))
                            (t
                             ;; In this case, no need to use
                             ;; `scan-sexps', we can use some
                             ;; `electric-pair--syntax-ppss' in this
                             ;; case (which uses the quicker
                             ;; `syntax-ppss' in some cases)
                             (let* ((ppss (electric-pair--syntax-ppss
                                           (1- (point))))
                                    (start (car (last (nth 9 ppss))))
                                    (opener (char-after start)))
                               (and start
                                    (eq (char-before pos)
                                        (or (electric-pair--with-syntax
                                                string-or-comment
                                              (matching-paren opener))
                                            opener))))))))
                   (actual-pair (if (> direction 0)
                                    (char-before (point))
                                  (char-after (point)))))
              (unless innermost
                (setq innermost (cons matched actual-pair)))
              (unless matched
                (setq outermost (cons matched actual-pair)))))))
    (save-excursion
      (while (not outermost)
        (condition-case err
            (electric-pair--with-syntax string-or-comment
              (cond (near-end (electric-pair--scan-near near-end))
                    ((and (null open-lists) (electric-pair--outermost-p)))
                    (t (scan-sexps (point) (- (point-max)))))
              (funcall at-top-level-or-equivalent-fn))
          (scan-error
           (cond ((or
                   ;; Some error happened and it is not of the "ended
                   ;; prematurely" kind...
                   (not (string-match "ends prematurely" (nth 1 err)))
                   ;; ... or we were in a comment and just came out of
                   ;; it.
                   (and string-or-comment
                        (not (nth 8 (syntax-ppss)))))
                  (funcall at-top-level-or-equivalent-fn))
                 (t
                  ;; Exit the sexp.
                  (goto-char (nth 3 err))
                  (let ((named (and (consp open-lists)
                                    (memq (point) open-lists))))
                    (setq open-lists (if named (cdr named) t)))
                  (funcall ended-prematurely-fn)))))))
    (cons innermost outermost)))

(defun electric-pair-near-string-bound ()
  "Return a line end near after point, or nil if none tells of open strings.
Where a string reaches over the first, that is the end of the line it ends
on: a string left open before turns the quotes there inside out, so that
line end is in a string too, and after a string of several lines it is not."
  (let* ((end (electric-pair--near-end (point)))
         (state (save-excursion (syntax-ppss end)))
         (limit (if (nth 3 state) (electric-pair--near-end end) end)))
    (if (memq limit (list end (point-max))) limit
      (save-excursion
        (goto-char end)
        (unless (nth 3 (parse-partial-sexp end limit nil nil state 'syntax-table))
          (skip-chars-forward "^\n" limit)
          (and (eolp) (point)))))))

(defvar electric-pair-string-bound-function #'electric-pair-near-string-bound
  "Next buffer position where strings are syntactically unexpected.
Value is a function called with no arguments and returning a
buffer position, or nil if it knows none: quotes are paired then.
Major modes may set this variable buffer-locally if they know a
better one.")

(defun electric-pair--unbalanced-strings-p (char)
  "Return non-nil if there are unbalanced strings started by CHAR."
  (let* ((selector-ppss (syntax-ppss))
         (relevant-ppss (save-excursion
                          (if (nth 4 selector-ppss) ; comment
                              (electric-pair--syntax-ppss
                               (progn
                                 (goto-char (nth 8 selector-ppss))
                                 (forward-comment (point-max))
                                 (skip-syntax-backward " >!")
                                 (point)))
                            (when-let* ((bound (funcall electric-pair-string-bound-function)))
                              (syntax-ppss bound)))))
         (string-delim (nth 3 relevant-ppss)))
    (or (eq t string-delim)
        (eq char string-delim))))

(defun electric-pair--inside-string-p (char)
  "Return non-nil if point is inside a string started by CHAR.

A comments text is parsed with `electric-pair-text-syntax-table'.
Also consider strings within comments, but not strings within
strings."
  ;; FIXME: could also consider strings within strings by examining
  ;; delimiters.
  (let ((ppss (electric-pair--syntax-ppss (point) '(comment))))
    (memq (nth 3 ppss) (list t char))))

(provide 'elec-pair-balance)

;;; elec-pair-balance.el ends here
