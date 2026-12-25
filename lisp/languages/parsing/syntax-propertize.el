;;; syntax-propertize.el --- applying `syntax-table' properties where needed  -*- lexical-binding: t -*-

;; Copyright (C) 2000-2026 Free Software Foundation, Inc.

;; Maintainer: emacs-devel@gnu.org
;; Keywords: internal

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

;; `syntax-propertize' runs the mode's `syntax-propertize-function' over the
;; text up to where `syntax-ppss' or redisplay needs it, a slice at a time.

;;; Code:

(eval-when-compile (require 'cl-lib))

(declare-function syntax-ppss-flush-cache "syntax" (beg &rest _ignored))

;;; Applying syntax-table properties where needed.

(defvar syntax-propertize-function nil
  ;; Rather than a -functions hook, this is a -function because it's easier
  ;; to do a single scan than several scans: with multiple scans, one cannot
  ;; assume that the text before point has been propertized, so syntax-ppss
  ;; gives unreliable results (and stores them in its cache to boot, so we'd
  ;; have to flush that cache between each function, and we couldn't use
  ;; syntax-ppss-flush-cache since that would not only flush the cache but also
  ;; reset syntax-propertize--done which should not be done in this case).
  "Mode-specific function to apply `syntax-table' text properties.
It is the work horse of `syntax-propertize', which is called by things like
Font-Lock and indentation.

It is given two arguments, START and END: the start and end of the text to
which `syntax-table' might need to be applied.  Major modes can use this to
override the buffer's syntax table for special syntactic constructs that
cannot be handled just by the buffer's syntax-table.

The specified function may call `syntax-ppss' on any position
before END, but if it calls `syntax-ppss' on some
position and later modifies the buffer on some earlier position,
then it is its responsibility to call `syntax-ppss-flush-cache' to flush
the now obsolete ppss info from the cache.

Note: When this variable is a function, it must apply _all_ the
`syntax-table' properties needed in the given text interval.
Using both this function and other means to apply these
properties won't work properly.")

(defvar syntax-propertize-chunk-size 500)

(defvar syntax-propertize-slice-size 16000
  "How many characters `syntax-propertize' does before it moves its frontier.
Each further slice of a call is twice as long: a mode may read a string
from its opener again in each.  A call cut short keeps nearly half its way.")

(defvar syntax-propertize-deadline nil
  "If non-nil, the `float-time' at which `syntax-propertize' gives up.
It then throws to `syntax-propertize-late', which whoever binds this must
catch, and binds it in the buffer it is meant for alone.  The slices finished
stay, so the next call goes on from there.")

(defvar-local syntax-propertize-extend-region-functions
  '(syntax-propertize-wholelines)
  "Special hook run just before proceeding to propertize a region.
This is used to allow major modes to help `syntax-propertize' find safe buffer
positions as beginning and end of the propertized region.  Its most common use
is to solve the problem of /identification/ of multiline elements by providing
a function that tries to find such elements and move the boundaries such that
they do not fall in the middle of one.
Each function is called with two arguments (START and END) and it should return
either a cons (NEW-START . NEW-END) or nil if no adjustment should be made.
These functions are run in turn repeatedly until they all return nil.
Put first the functions more likely to cause a change and cheaper to compute.")
;; Mark it as a special hook which doesn't use any global setting
;; (i.e. doesn't obey the element t in the buffer-local value).

(defvar syntax-wholeline-max 10000
  "Maximum line length for syntax operations.
If lines are longer than that, syntax operations will treat them as chunks
of this size.  Misfontification may then occur.
This is a tradeoff between correctly applying the syntax rules,
and avoiding major slowdown on pathologically long lines.")

(defun syntax--lbp (&optional arg)
  "Like `line-beginning-position' but obeying `syntax-wholeline-max'."
  (let ((pos (point))
        (res (line-beginning-position arg)))
    (cond
     ((< (abs (- pos res)) syntax-wholeline-max) res)
     ;; For lines that are too long, round to the nearest multiple of
     ;; `syntax-wholeline-max'.  We use rounding rather than just
     ;; (min res (+ pos syntax-wholeline-max)) so that repeated calls
     ;; to `syntax-propertize-wholelines' don't keep growing the bounds,
     ;; i.e. it really behaves like additional line-breaks.
     ((< res pos)
      (let ((max syntax-wholeline-max))
        (max (point-min) (* max (truncate pos max)))))
     (t
      (let ((max syntax-wholeline-max))
        (min (point-max) (* max (ceiling pos max))))))))

(defun syntax-propertize-wholelines (beg end)
  "Extend the region delimited by BEG and END to whole lines.
This function is useful for
`syntax-propertize-extend-region-functions';
see Info node `(elisp) Syntax Properties'."
  ;; This let-binding was taken from
  ;; `font-lock-extend-region-wholelines' where it was used to avoid
  ;; inf-looping (Bug#21615) but for some reason it was not applied
  ;; here in syntax.el and was used only for the "beg" side.
  (let ((inhibit-field-text-motion t))
    (let ((new-beg (progn (goto-char beg)
                          (if (bolp) beg
                            (syntax--lbp))))
          (new-end (progn (goto-char end)
                          (if (bolp) end
                            (syntax--lbp 2)))))
      (unless (and (eql beg new-beg) (eql end new-end))
        (cons new-beg new-end)))))

(defun syntax-propertize-multiline (beg end)
  "Let `syntax-propertize' pay attention to the syntax-multiline property."
  (when (and (> beg (point-min))
	     (get-text-property (1- beg) 'syntax-multiline))
    (setq beg (or (previous-single-property-change beg 'syntax-multiline)
		  (point-min))))
  ;;
  (when (get-text-property end 'syntax-multiline)
    (setq end (or (text-property-any end (point-max)
				     'syntax-multiline nil)
		  (point-max))))
  (cons beg end))

(defun syntax-propertize--shift-groups-and-backrefs (re n)
  (let ((new-re (replace-regexp-in-string
                 "\\\\(\\?\\([0-9]+\\):"
                 (lambda (s)
                   (replace-match
                    (number-to-string
                     (+ n (string-to-number (match-string 1 s))))
                    t t s 1))
                 re t t))
        (pos 0))
    (while (string-match "\\\\\\([0-9]+\\)" new-re pos)
      (setq pos (+ 1 (match-beginning 1)))
      (when (save-match-data
              ;; With \N, the \ must be in a subregexp context, i.e.,
              ;; not in a character class or in a \{\} repetition.
              (subregexp-context-p new-re (match-beginning 0)))
        (let ((shifted (+ n (string-to-number (match-string 1 new-re)))))
          (when (> shifted 9)
            (error "There may be at most nine back-references"))
          (setq new-re (replace-match (number-to-string shifted)
                                      t t new-re 1)))))
    new-re))

(defmacro syntax-propertize-precompile-rules (&rest rules)
  "Return a precompiled form of RULES to pass to `syntax-propertize-rules'.
The arg RULES can be of the same form as in `syntax-propertize-rules'.
The return value is an object that can be passed as a rule to
`syntax-propertize-rules'.
I.e. this is useful only when you want to share rules among several
`syntax-propertize-function's."
  (declare (debug syntax-propertize-rules))
  ;; Precompile?  Yeah, right!
  ;; Seriously, tho, this is a macro for 2 reasons:
  ;; - we could indeed do some pre-compilation at some point in the future,
  ;;   e.g. fi/when we switch to a DFA-based implementation of
  ;;   syntax-propertize-rules.
  ;; - this lets Edebug properly annotate the expressions inside RULES.
  `',rules)

(defmacro syntax-propertize-rules (&rest rules)
  "Make a function that applies RULES for use in `syntax-propertize-function'.
The function will scan the buffer, applying the rules where they match.
The buffer is scanned a single time, like \"lex\" would, rather than once
per rule.

Each RULE can be a symbol, in which case that symbol's value should be,
at macro-expansion time, a precompiled set of rules, as returned
by `syntax-propertize-precompile-rules'.

Otherwise, RULE should have the form (REGEXP HIGHLIGHT1 ... HIGHLIGHTn), where
REGEXP is an expression (evaluated at time of macro-expansion) that returns
a regexp, and where HIGHLIGHTs have the form (NUMBER SYNTAX) which means to
apply the property SYNTAX to the chars matched by the subgroup NUMBER
of the regular expression, if NUMBER did match.
SYNTAX is an expression that returns a value to apply as `syntax-table'
property.  Some expressions are handled specially:
- if SYNTAX is a string, then it is converted with `string-to-syntax';
- if SYNTAX has the form (prog1 EXP . EXPS) then the value returned by EXP
  will be applied to the buffer before running EXPS and if EXP is a string it
  is also converted with `string-to-syntax'.
The SYNTAX expression is responsible to save the `match-data' if needed
for subsequent HIGHLIGHTs.
Also SYNTAX is free to move point, in which case RULES may not be applied to
some parts of the text or may be applied several times to other parts.

Note: There may be at most nine back-references in the REGEXPs of
all RULES in total."
  (declare
   (debug (&rest &or symbolp            ;FIXME: edebug this eval step.
                 (def-form ;; `def-' needed to debug during macroexpansion.
                  &rest (numberp
                         [&or stringp   ;FIXME: Use &wrap
                              ;; `def-' because this is the body of a function.
                              ("prog1" [&or stringp def-form] def-body)
                              def-form])))))
  (let ((newrules nil))
    (while rules
      (if (symbolp (car rules))
          (setq rules (append (symbol-value (pop rules)) rules))
        (push (pop rules) newrules)))
    (setq rules (nreverse newrules)))
  (let* ((offset 0)
         (branches '())
         ;; We'd like to use a real DFA-based lexer, usually, but since Emacs
         ;; doesn't have one yet, we fallback on building one large regexp
         ;; and use groups to determine which branch of the regexp matched.
         (re
          (mapconcat
           (lambda (rule)
             (let* ((orig-re (eval (car rule) t))
                    (re orig-re))
               (when (and (assq 0 rule) (cdr rules))
                 ;; If there's more than 1 rule, and the rule want to apply
                 ;; highlight to match 0, create an extra group to be able to
                 ;; tell when *this* match 0 has succeeded.
                 (incf offset)
                 (setq re (concat "\\(" re "\\)")))
               (setq re (syntax-propertize--shift-groups-and-backrefs re offset))
               (let ((code '())
                     (condition
                      (cond
                       ((assq 0 rule) (if (zerop offset) t
                                        `(match-beginning ,offset)))
                       ((and (cdr rule) (null (cddr rule)))
                        `(match-beginning ,(+ offset (car (cadr rule)))))
                       (t
                        `(or ,@(mapcar
                                (lambda (case)
                                  `(match-beginning ,(+ offset (car case))))
                                (cdr rule))))))
                     (nocode t)
                     (offset offset))
                 ;; If some of the subgroup rules include Elisp code, then we
                 ;; need to set the match-data so it's consistent with what the
                 ;; code expects.  If not, then we can simply use shifted
                 ;; offset in our own code.
                 (unless (zerop offset)
                   (dolist (case (cdr rule))
                     (unless (stringp (cadr case))
                       (setq nocode nil)))
                   (unless nocode
                     (push `(let ((md (match-data 'ints)))
                              ;; Keep match 0 as is, but shift everything else.
                              (setcdr (cdr md) (nthcdr ,(* (1+ offset) 2) md))
                              (set-match-data md))
                           code)
                     (setq offset 0)))
                 ;; Now construct the code for each subgroup rules.
                 (dolist (case (cdr rule))
                   (cl-assert (null (cddr case)))
                   (let* ((gn (+ offset (car case)))
                          (action (nth 1 case))
                          (thiscode
                           (cond
                            ((stringp action)
                             `((put-text-property
                                (match-beginning ,gn) (match-end ,gn)
                                'syntax-table
                                ',(string-to-syntax action))))
                            ((eq (car-safe action) 'ignore)
                             (cdr action))
                            ((eq (car-safe action) 'prog1)
                             (if (stringp (nth 1 action))
                                 `((put-text-property
                                    (match-beginning ,gn) (match-end ,gn)
                                    'syntax-table
                                    ',(string-to-syntax (nth 1 action)))
                                   ,@(nthcdr 2 action))
                               `((let ((mb (match-beginning ,gn))
                                       (me (match-end ,gn)))
                                   ,(macroexp-let2 nil syntax (nth 1 action)
                                      `(progn
                                         (if ,syntax
                                             (put-text-property
                                              mb me 'syntax-table ,syntax))
                                         ,@(nthcdr 2 action)))))))
                            (t
                             `((let ((mb (match-beginning ,gn))
                                     (me (match-end ,gn))
                                     (syntax ,action))
                                 (if syntax
                                     (put-text-property
                                      mb me 'syntax-table syntax))))))))

                     (if (or (not (cddr rule)) (zerop gn))
                         (setq code (nconc (nreverse thiscode) code))
                       (push `(if (match-beginning ,gn)
                                  ;; Try and generate clean code with no
                                  ;; extraneous progn.
                                  ,(if (null (cdr thiscode))
                                       (car thiscode)
                                     `(progn ,@thiscode)))
                             code))))
                 (push (cons condition (nreverse code))
                       branches))
               (incf offset (regexp-opt-depth orig-re))
               re))
           rules
           "\\|")))
    `(lambda (start end)
       (goto-char start)
       (while (and (< (point) end)
                   (re-search-forward ,re end t))
         (cond ,@(nreverse branches))))))

(defun syntax-propertize-via-font-lock (keywords)
  "Propertize for syntax using font-lock syntax.
KEYWORDS obeys the format used in `font-lock-syntactic-keywords'.
The return value is a function (with two parameters, START and
END) suitable for `syntax-propertize-function'."
  (lambda (start end)
    (with-no-warnings
      (let ((font-lock-syntactic-keywords keywords))
        (font-lock-fontify-syntactic-keywords-region start end)
        ;; In case it was eval'd/compiled.
        (setq keywords font-lock-syntactic-keywords)))))

(defvar-local syntax-ppss-table nil
  "Syntax-table to use during `syntax-ppss', if any.")

(defun syntax-propertize--in-process-p ()
  "Non-nil if we're inside `syntax-propertize'.
This is used to avoid infinite recursion as well as to handle cases where
`syntax-ppss' is called when the final `syntax-table' properties have not
yet been setup, in which case we may end up putting invalid info into the cache.
It's also used so that `syntax-ppss-flush-cache' can be used from within
`syntax-propertize' without ruining the `syntax-table' already set."
  (eq syntax-propertize--done most-positive-fixnum))

(defvar-local syntax-ppss--updated-cache nil)

(defun syntax-propertize (pos)
  "Ensure that syntax-table properties are set until POS (a buffer point).
A quit or a throw on the way keeps the slices finished."
  (when (< syntax-propertize--done pos)
    (setq pos (+ pos 0))                ; Of a marker, its position.
    (if (memq syntax-propertize-function '(nil ignore))
        (setq syntax-propertize--done (max (point-max) pos))
      (setq-local parse-sexp-lookup-properties t)
      (when (< syntax-propertize--done (point-min))
        ;; *Usually* syntax-propertize is called via syntax-ppss which
        ;; takes care of adding syntax-ppss-flush-cache to b-c-f, but this
        ;; is not *always* the case, so since we share a single "flush" function
        ;; between syntax-ppss and syntax-propertize, we also have to make
        ;; sure the flush function is installed here (bug#29767).
        (add-hook 'before-change-functions
	          #'syntax-ppss-flush-cache 99 t))
      (save-excursion
        (save-restriction
          ;; As Font Lock does.  Text a narrowing hides or cuts through would
          ;; else be read in part or not at all, and count as read for good.
          (unless (bound-and-true-p font-lock-dont-widen) (widen))
          (with-silent-modifications
            (with-syntax-table (or syntax-ppss-table (syntax-table))
              (make-local-variable 'syntax-propertize--done) ;Just in case!
              ;; Make sure we let-bind it only buffer-locally.
              (make-local-variable 'syntax-ppss--updated-cache)
              (syntax-propertize--slices pos))))))))

(defun syntax-propertize--slices (pos)
  "Propertize the text up to POS, a slice at a time."
  (let ((from syntax-propertize--done) (deadline syntax-propertize-deadline)
        (size (if syntax-propertize-deadline syntax-propertize-chunk-size
                syntax-propertize-slice-size))
        (syntax-ppss--updated-cache nil))
    (unwind-protect
        (while (let ((start (and deadline (syntax-propertize--in-time deadline))))
                 (setq from (min from (syntax-propertize--slice pos size))
                       size (if start (syntax-propertize--fitting size start deadline) (* 2 size)))
                 (< syntax-propertize--done (min pos (point-max)))))
      (when syntax-ppss--updated-cache
        ;; The mode's functions called `syntax-ppss': flush the states the
        ;; new properties may have put out of date.  Not after each slice,
        ;; which would send the next one's first call back to where FROM is.
        (let ((syntax-propertize--done most-positive-fixnum)) ; Keep it.
          (syntax-ppss-flush-cache from))))))

(defun syntax-propertize--in-time (deadline)
  "Return the time, or throw to `syntax-propertize-late' if it is past DEADLINE."
  (let ((now (float-time)))
    (if (< now deadline) now (throw 'syntax-propertize-late t))))

(defun syntax-propertize--fitting (size start deadline)
  "The size of the slice after one of SIZE begun at START, to end by DEADLINE."
  (let* ((now (float-time)) (took (max (- now start) 1e-6)))
    (max syntax-propertize-chunk-size
         (min (* 2 size) (truncate (* size (/ (- deadline now) took)))))))

(defun syntax-propertize--slice (pos size)
  "Propertize the next SIZE characters of the text up to POS.
Return where that began."
  (let* ((start (max (min syntax-propertize--done (point-max)) (point-min)))
         (end (if (< (+ start size) (min pos (point-max))) (+ start size)
                (max pos (min (point-max) (+ start syntax-propertize-chunk-size)))))
         (first t) (repeat t))
    (while repeat
      (setq repeat nil)
      (run-hook-wrapped
       'syntax-propertize-extend-region-functions
       (lambda (f)
         ;; Bind `syntax-propertize--done' to avoid recursion!
         (let* ((syntax-propertize--done most-positive-fixnum)
                (new (save-match-data (funcall f start end))))
           (unless (or (null new)
                       (and (>= (car new) start) (<= (cdr new) end)))
             ;; Never back from END, or the slices would not end.
             (setq start (car new) end (max (cdr new) (min end (point-max))))
             ;; Another function already seen may answer otherwise now.
             (unless first (setq repeat t))))
         (setq first nil))))
    ;; Flush the ppss cache from where the functions moved START to.
    (syntax-ppss-flush-cache start)
    ;; Callers of `syntax-ppss' read groups after it.
    (save-match-data (syntax-propertize--run start end pos))
    start))

(defvar treesit--syntax-propertize-start)

(defun syntax-propertize--treeless (start)
  "Have the text from START propertized again once it has a tree."
  (setq treesit--syntax-propertize-start
        (min start (or treesit--syntax-propertize-start start))))

(defun syntax-propertize--run (start end pos)
  "Propertize START to END, a slice on the way to POS.
A quit or a throw (`while-no-input') puts the frontier back where it was,
at START at most; an error leaves the text up to POS plain and done.
Text whose mode asks a tree it cannot have (`treesit-parse-error') is
plain too, with no error: most who ask for syntax run by themselves."
  (let ((frontier syntax-propertize--done) (over nil))
    (unwind-protect
        (handler-bind ((error (lambda (_) (setq over 'error))))
          ;; Move the limit before calling the function, so it's
          ;; done in case of errors.
          (setq syntax-propertize--done end)
          (remove-text-properties start end
                                  '(syntax-table nil syntax-multiline nil))
          ;; Bind `syntax-propertize--done' to avoid recursion!
          (let ((syntax-propertize--done most-positive-fixnum))
            (condition-case nil
                (funcall syntax-propertize-function start end)
              (treesit-parse-error (syntax-propertize--treeless start))))
          (setq over t))
      (cond ((null over) (syntax-ppss-flush-cache frontier))
            ((eq over 'error)
             (syntax-ppss-flush-cache start) ; START may be before the call's.
             (when (< end pos)
               (remove-text-properties end (min pos (point-max))
                                       '(syntax-table nil syntax-multiline nil)))
             (setq syntax-propertize--done (max end pos)))))))

;;; Link syntax-propertize with syntax.c.

(defvar syntax-propertize-chunks
  ;; We're not sure how far we'll go.  In my tests, using chunks of 2000
  ;; brings the overhead to something negligible.  Passing ‘charpos’ directly
  ;; also works (basically works line-by-line) but results in an overhead which
  ;; I thought was a bit too high (like around 50%).
  2000)

(defun internal--syntax-propertize (charpos)
  ;; FIXME: Called directly from C.
  (save-match-data
    (syntax-propertize (min (+ syntax-propertize-chunks charpos) (point-max)))))

(provide 'syntax-propertize)

;;; syntax-propertize.el ends here
