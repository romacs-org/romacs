;;; rmc-answers.el --- how a question says the keys that answer it  -*- lexical-binding: t -*-

;; Copyright (C) 2016-2026 Free Software Foundation, Inc.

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

;; A question and its choices, laid out for a room: their keys and names,
;; what parts them, what gives way where not all of it fits, and the key
;; of the help.  Nothing here asks or shows anything; rmc.el does, and
;; rmc-card.el draws the help.

;;; Code:

(require 'rmc-card)

(defun rmc--help-key (choices)
  "The key that shows the help of CHOICES in their question, or nil.
It is what `rmc-help-choice' put in them, where that always shows, else `?', or
`help-char' where that is one of them."
  (pcase (assq 'help choices)
    (`(help ,key . ,when) (and (eq when t) key))
    (_ (seq-find (lambda (key) (not (assq key choices))) (list ?? help-char)))))

(defun rmc-help-choice (taken when)
  "The help among a question's choices, (help KEY . WHEN).
KEY is the first of `help-char' and `?' that TAKEN, a predicate, does not hold
for: none that answers.  It shows always with a `help-form', and else where the
question is `cut', or also without the choices' names, as WHEN says."
  (let ((key (seq-find (lambda (key) (not (funcall taken key))) (list help-char ??))))
    `(help ,key . ,(or (and help-form (eq key help-char)) when))))

(defun rmc--offer-help (choices text)
  "CHOICES, with their help only where they are not all named by the question.
It is always offered where one of them has a description or the help has TEXT."
  (if (or text (seq-some #'caddr choices)) choices `(,@choices (help ,(rmc--help-key choices) . named))))

(defun rmc--form (columns rows question named keys)
  "How a question says its choices, (PLACE . ITEMS).
PLACE is `beside' the question or `under' it.  NAMED and KEYS are ways to say
them, with names and without, the longest first: each (WIDTH . ITEMS), with the
columns ITEMS take in one row.  The last of KEYS, all in one item, is for a room
no row of which holds another.  Names are all in one row or not said.  COLUMNS
are the room's, ROWS those left under the question and QUESTION the columns of
its last row."
  (let* ((dotted (butlast keys)) (tight (when (and dotted (> (caar (last dotted)) columns)) (last keys)))
         (put (lambda (place ways)
                (when-let* ((room (if (eq place 'beside) (- columns question 2) (if (> rows 0) columns 0)))
                            (way (seq-find (lambda (way) (<= (car way) room)) ways)))
                  (cons place (cdr way))))))
    (or (funcall put 'beside named) (funcall put 'under named) (funcall put 'beside dotted) (funcall put 'under dotted)
        (funcall put 'beside tight) (cons 'under (cdar (or tight (last dotted)))))))

(defun rmc--item-rows (items columns)
  "ITEMS, strings, in rows of COLUMNS that end between two of them."
  (let ((dot (propertize " · " 'face '(:inherit default :weight normal))) rows)
    (dolist (item items (nreverse rows))
      (let ((row (if rows (concat (car rows) dot item))))
        (if (and row (<= (romacs-layer--toast-width row) columns)) (setcar rows row) (push item rows))))))

(defun rmc--items-from (used items columns rows)
  "ITEMS after a question whose last row has USED of COLUMNS: in rows under it.
Where ROWS do not hold them they start beside it."
  (let ((under (rmc--item-rows items columns)) beside)
    (when (length> under rows)
      (while (and items (<= (+ used (romacs-layer--toast-width (car (rmc--item-rows (append beside (list (car items))) most-positive-fixnum)))) columns))
        (setq beside (append beside (list (pop items)))))
      (setq under (rmc--item-rows items columns)))
    (concat (car (rmc--item-rows beside most-positive-fixnum)) (and under "\n") (string-join under "\n"))))

(defun rmc--lay-out (question named keys columns rows)
  "QUESTION and its choices, NAMED or by their KEYS, as `rmc--form' says.
NAMED and KEYS are lists of ways to say them, each a list of strings, one for a
choice.  COLUMNS and ROWS are the room's.  The text cursor stands a blank after
QUESTION, whatever follows.  The spaces at the end are the room for a refusal:
for its mark, and where the last row has it for its words too."
  (pcase-let*
      ((one (lambda (items) (car (rmc--item-rows items most-positive-fixnum))))
       (wide (lambda (items) (cons (+ rmc--sign-room (romacs-layer--toast-width (or (funcall one items) ""))) items)))
       (wrap (lambda (columns) (rmc--card-rows (split-string question "\n") (max 1 columns))))
       ;; Its last row has the cursor, and the mark where no key follows.
       (short (- columns 3))
       (lines (funcall wrap columns))
       (lines (if (> (rmc--widest (last lines)) short) (funcall wrap short) lines))
       (`(,place . ,items) (rmc--form columns (- rows (length lines)) (romacs-layer--toast-width (car (last lines)))
                                      (mapcar wide named) (mapcar wide keys)))
       (text (concat (string-join lines "\n") " " (propertize " " 'cursor t)
                     (cond ((not items) "")
                           ((eq place 'beside) (funcall one items))
                           (t (rmc--items-from (+ 2 (rmc--widest (last lines))) items (- columns rmc--sign-room) (- rows (length lines)))))))
       (free (- columns (rmc--widest (last (split-string text "\n"))))))
    (concat text (make-string (if (>= free rmc--refusal-room) rmc--refusal-room (max 0 (min free rmc--sign-room))) ?\s))))

(defun rmc--ways (choices how)
  "The ways to say CHOICES, (NAMED . KEYS) as `rmc--lay-out' takes them.
HOW is as in `rmc--question'."
  (let* ((help (and (memq how '(nil full)) (rmc--help-key choices)))
         (choices (assq-delete-all 'help (copy-sequence choices)))
         (stay (propertize "\u00a0" 'display '(space :width 1)))
         (face (if (facep 'romacs-popup-key) 'romacs-popup-key 'help-key-binding))
         (key (lambda (choice) (propertize (key-description (vector (car choice))) 'face face)))
         (named (lambda (choice) (concat (funcall key choice) stay (propertize (cadr choice) 'face '(:inherit default :weight normal)))))
         ;; The help's key gives up its name before anything wraps,
         ;; but alone it keeps it in a row of its own.
         (helps (if help (list (list (funcall named (list help "help"))) (list (funcall key (list help)))) '(nil)))
         (say (lambda (say) (mapcar (lambda (help) (append (mapcar say choices) help)) helps))))
    (cons (unless (or (memq how '(alone keys)) (and choices (not (cadar choices)))) (take (if choices 2 1) (funcall say named)))
          (unless (eq how 'alone)
            (let ((keys (funcall say key))) `(,@keys (,(string-join (car (last keys)) " "))))))))

(defun rmc--dress (question)
  "Give QUESTION its faces: its first and last lines ask, those between tell.
Return it."
  (let ((above (string-search "\n" question)) (below (string-match-p "[^\n]*\\'" question)))
    (when (and above (< (1+ above) below))
      (add-face-text-property (1+ above) below '(:inherit default :weight normal) t question))
    (dolist (part `((0 . ,(or above (length question))) (,below . ,(length question))))
      (add-face-text-property (car part) (cdr part) 'minibuffer-prompt t question)))
  question)

(defun rmc--hides-p (question prompt choices)
  "Whether QUESTION, laid out, lacks what its help is for (`rmc-help-choice')."
  (pcase (assq 'help choices)
    ((and help `(help ,(and key (guard key)) . ,(and when (or 'cut 'named))))
     (not (and (not (rmc--left-out question prompt))
               (or (eq when 'cut) (rmc--names-p question (remq help choices))))))))

(defun rmc--question (prompt choices &optional room how)
  "PROMPT, the keys and names of CHOICES and the key of the help, if any.
In ROOM, (COLUMNS ROWS . MORE) as `rmc--fits-p' takes it, they are in rows
\(`rmc--lay-out').  Where it does not hold them all PROMPT is cut
\(`rmc--cut'), whatever is said: the text cursor after it stays.
Without ROOM they are in one.  HOW is what a card leaves to
say: `alone' no key, `named' all but the help's, `keys' those without names, or
`full', the default."
  (pcase-let* ((`(,columns ,rows . ,more) room) (question (string-trim-right prompt))
               (lay (lambda (question how)
                      (pcase-let ((`(,named . ,keys) (rmc--ways choices how))) (rmc--lay-out question named keys columns rows)))))
    (setq question (rmc--dress (rmc--number question (or rows 0))))
    (if (not columns)
        (concat question " " (propertize " " 'cursor t) (car (rmc--item-rows (caar (rmc--ways choices how)) most-positive-fixnum)))
      (let* ((fits (lambda (text) (apply #'rmc--fits-p (funcall lay text 'full) columns rows more)))
             (cut (rmc--once (list 'cut prompt choices room) (lambda () (rmc--cut question columns rows fits)))) (laid (funcall lay cut how)))
        (if (rmc--hides-p laid prompt choices)
            (rmc--question prompt `((help ,(cadr (assq 'help choices)) . t) . ,choices) room how)
          laid)))))

(defun rmc--question-in (room prompt choices how)
  "PROMPT and CHOICES as `rmc--question' has them in ROOM and HOW.
Where they do not fit it has the key of their help alone, whose card has them."
  (let ((question (rmc--question prompt choices room how)) (help (or (cadr (assq 'help choices)) (rmc--help-key choices))))
    (if (or (not room) (not help) (apply #'rmc--fits-p question room)) question
      (rmc--question prompt `((help ,help . t)) room how))))

(defun rmc--nameless-p (choices)
  "Whether CHOICES are keys alone, which their prompt names."
  (let ((choice (seq-find (lambda (choice) (not (eq (car choice) 'help))) choices))) (and choice (not (cadr choice)))))

(defun rmc-plain-p (prompt)
  "Whether PROMPT shows as its own characters, with none hidden or replaced.
Only such a question can be measured and cut by them."
  (seq-every-p (lambda (property) (not (text-property-not-all 0 (length prompt) property nil prompt))) '(display invisible category)))

(defun rmc--cut-in (room prompt choices &optional how)
  "PROMPT, whose CHOICES have no names, cut to ROOM, or nil where that has it all.
It has the keys of the choices and of the help, as in `rmc-read-key', and its
text cursor as in `rmc--question', whose HOW says if the help's key is one."
  (unless (apply #'rmc--fits-p prompt `(,@room t))
    (let ((prompt (copy-sequence prompt)))
      (if (rmc--keys-lost-p prompt choices) (rmc--question-in room (rmc--without-keys prompt choices) choices how)
        (rmc--dress prompt)
        (let ((cut (rmc--cut-to-keys prompt (and (memq how '(nil full)) (cadr (assq 'help choices))) choices room)))
          (concat (string-remove-suffix
                   rmc--cursor-room
                   (string-join (rmc--card-rows (split-string (concat (string-trim-right cut) rmc--cursor-room) "\n") (car room)) "\n"))
                  " " (propertize " " 'cursor t)))))))

(provide 'rmc-answers)

;;; rmc-answers.el ends here
