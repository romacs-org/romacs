;;; rmc-card.el --- the help of a multiple choice question in a card  -*- lexical-binding: t -*-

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

;; What a question's choices do, in pages of a card that hangs from the
;; question or stands over it.  rmc.el asks the question; this says where
;; its card goes, what is on each page and whose card gives way.  And what
;; is left of a question too long for its room.

;;; Code:

;; A question measures its text without layers too, in batch.
(dolist (function '(romacs-layer--painted-height romacs-layer--toast-abbreviate romacs-layer--toast-line romacs-layer--toast-text
                    romacs-layer--toast-width romacs-layer--untab))
  (autoload function "romacs-layer-text"))
(declare-function romacs-chrome-bottom "romacs-chrome" (&optional frame except))
(declare-function romacs-chrome-root-frame "romacs-chrome" (&optional frame))
(declare-function romacs-chrome-top "romacs-chrome" (&optional frame))
(declare-function romacs-layer--box "romacs-layer-text" (frame))
(declare-function romacs-layer--frame-of "romacs-layer" (buffer &optional root))
(declare-function romacs-layer--toast-area "romacs-layer" ())
(declare-function romacs-layer--question-p "romacs-layer-text" (toast))
(declare-function romacs-layer-toast-hide-text "romacs-layer" (text))
(declare-function romacs-popup-padding "romacs-popup" (kind))
(declare-function romacs-popup-clear-drawers "romacs-popup-view" (root left width))
(declare-function romacs-popup-dim-menus "romacs-popup-view" ())
(declare-function romacs-popup-hide "romacs-popup" (buffer))
(declare-function romacs-popup-kind-p "romacs-popup" (kind buffer))
(declare-function romacs-popup-room "romacs-popup" (kind))
(declare-function romacs-popup-show "romacs-popup" (kind buffer &rest args))
(defvar romacs-layer--question)
(defvar romacs-layer--toasts)
(defvar romacs-layer-margin)

(defconst rmc--card-gap -10
  "Pixels between a question and the card by it: the card hangs from under the
question, by the round of a corner, so that no text shows between the two.")

(defconst rmc--card-air 10
  "Pixels between that edge of the question and the card's text, as at its end.")

(defconst rmc--card-turn-air 6 "Pixels over a card's last row, which turns its pages, where they are free.")

(defvar-local rmc--card nil
  "What this buffer's card says, (HELP KEY PAGE SAY).
HELP is (PROMPT CHOICES . TEXT), any of them nil; KEY the key that turns the
pages or nil; PAGE the one shown.  SAY is a function that shows the question
as it fits now and returns what it shows, with the numbers of `rmc--number', or
nil where a dialog asks.  It
takes how, as `rmc--question' does, or (HOW . COLUMNS) for a toast as wide as
its card.  The read alone calls it with nil, for as
it was, and a redraw with `same'; then whether a key was refused.")

(defun rmc--card-p ()
  "Whether help shows in a card: on a display with layers."
  (and (display-graphic-p) (require 'romacs-popup nil t)))

(defun rmc--choice-lines (choices columns)
  "What CHOICES do: a line each of the key, the name and the description.
Descriptions start in one column, at most half of COLUMNS from the left,
where a long one goes on."
  (let* ((widest (lambda (strings) (apply #'max 0 (mapcar #'string-width strings))))
         (pad (lambda (string to) (concat string (make-string (max 0 (- to (string-width string))) ?\s))))
         (key (lambda (choice) (key-description (vector (car choice)))))
         (names (+ 2 (funcall widest (mapcar key choices))))
         (texts (min (/ columns 2) (+ names 2 (funcall widest (mapcar #'cadr (seq-filter #'caddr choices)))))))
    (mapcar (lambda (choice)
              (let ((named (concat (funcall pad (propertize (funcall key choice) 'face 'romacs-popup-key) names) (cadr choice)))
                    (text (caddr choice)))
                (propertize (if text (concat (funcall pad named (- texts 2)) "  " (propertize text 'face 'romacs-ui-muted))
                              named)
                            'rmc-choice choice
                            'wrap-prefix (make-string (if text texts names) ?\s))))
            choices)))

(defun rmc--help-lines (help columns)
  "The lines of HELP, as in `rmc--card', its parts an empty line apart.
What the question lacks is first, then what the keys do
\(but see `rmc--help-in-order').
Descriptions keep to COLUMNS as in `rmc--choice-lines'."
  (pcase-let* ((`(,prompt ,choices . ,text) help)
               (lines (and text (split-string (string-trim-right text) "\n"))))
    (append (and prompt (split-string prompt "\n")) (and prompt (or choices text) '(""))
            (rmc--choice-lines choices columns) (and choices text '("")) lines)))

(defun rmc--card-rows (lines columns &optional whole most)
  "LINES as rows of at most COLUMNS, of each line the first MOST if not nil.
A file name too long for one loses its start unless WHOLE."
  (mapcan (lambda (line) (romacs-layer--toast-line (romacs-layer--untab line) columns most whole)) lines))

(defun rmc--fits-p (text columns rows &optional height buffer whole)
  "Whether ROWS rows of COLUMNS hold TEXT, and HEIGHT pixels if not nil.
It is painted as in BUFFER, with its file names WHOLE as in `rmc--card-rows'.
No room is too low for a single row."
  (let ((laid (rmc--card-rows (split-string text "\n") columns whole (1+ rows))))
    (and (not (length> laid rows))
         (or (not height) (length= laid 1) (<= (romacs-layer--painted-height laid buffer) height)))))

(defconst rmc--most-near 12 "How many numbers past a boundary `rmc--most' tries.")

(defun rmc--most (fits most &optional near)
  "MOST if FITS, a predicate, holds for it, else a smaller number that does.
It is by a boundary, found by halves, or 0.  Rows end between words, so some
numbers a little past one that does not fit may: NEAR says how many to try, or
`rmc--most-near' are."
  (if (or (<= most 0) (funcall fits most)) most
    (let ((low 0) (high most))
      (while (> (- high low) 1)
        (let ((middle (/ (+ low high) 2)))
          (if (funcall fits middle) (setq low middle) (setq high middle))))
      (or (seq-find fits (number-sequence (min (1- most) (+ low (or near rmc--most-near))) (1+ low) -1)) low))))

(defun rmc--whole-in-toast-p (prompt)
  "Whether a toast has a room that says all of PROMPT."
  (seq-some (lambda (room) (apply #'rmc--told-p prompt prompt room)) (rmc--toast-rooms)))

(defun rmc--keys-at (prompt choices)
  "Where the keys that PROMPT ends in begin, or nil if it does not name them so.
They are in brackets, with the keys of CHOICES alone or in one word, and nothing
of what they do: that is of the question."
  (when-let* ((at (string-match rmc--keys-regexp prompt)))
    (let ((words (split-string (substring prompt at) "[] \t:,/|()[`']+" t)))
      (and words (seq-every-p (lambda (word) (or (member word '("Type" "type" "or" "and" "?")) (key-valid-p word)
                                                 (seq-every-p (lambda (key) (assq key choices)) word)))
                              words)
           at))))

(defun rmc--keys-lost-p (prompt choices)
  "Whether the end of PROMPT, which stays where it is cut, leaves out some CHOICES.
Not counted are the keys that a text has no letter for, and a capital is named
by its small letter."
  (when choices
    (let* ((at (rmc--keys-at prompt choices)) (end (and at (append (substring prompt at) nil)))
           (lost (lambda (key) (and (characterp key) (> key ?\s) (/= key ?\d) (not (memq key end)) (not (memq (downcase key) end))))))
      (seq-some (lambda (choice) (funcall lost (car choice))) choices))))

(defun rmc--without-keys (prompt choices)
  "PROMPT without the keys of CHOICES it ends in: a line of all follows."
  (substring prompt 0 (rmc--keys-at prompt choices)))

(defconst rmc--cursor-room "\u00a0\u00a0" "What keeps a row's end free for a blank and the text cursor.")

(defun rmc--cut-to-keys (prompt help &optional choices room)
  "PROMPT, or as much of its start and end as its toast holds with its keys.
Those are of CHOICES, as `rmc--keys-at' takes them.  In ROOM it is always cut.
What is cut names the key HELP too, if not nil."
  (if (and (not room) (rmc--whole-in-toast-p prompt)) prompt
    (pcase-let* ((`(,columns ,rows . ,more) (or room (car (last (rmc--toast-rooms))))) (at (rmc--keys-at prompt choices))
                 (prompt (rmc--number prompt rows))
                 (question (substring prompt 0 at)) (keys (if at (substring prompt at) " ")) (key (if help (key-description (vector help)) ""))
                 (help (if (string-search key keys) "" (propertize key 'face 'help-key-binding)))
                 (fits (lambda (text) (apply #'rmc--fits-p (if room (concat (string-trim-right text) rmc--cursor-room) text) columns rows more)))
                 (ends (or (seq-find fits `(,@(unless (equal help "") (list (concat keys help " help ") (concat keys help " "))) ,keys)) keys))
                 (said (rmc--cut question columns rows (lambda (text) (funcall fits (concat text ends))))))
      (concat said ends))))

(defun rmc--measured (rows line)
  "ROWS, each taller than LINE pixels with its height in the property `rmc-lines'."
  (if (<= (romacs-layer--painted-height rows) (* line (length rows))) rows
    (mapcar (lambda (row)
              (let ((height (if (equal row "") line (romacs-layer--painted-height (list row)))))
                (if (> height line) (propertize row 'rmc-lines (/ height (float line))) row)))
            rows)))

(defun rmc--lines (rows)
  "The lines of plain text as high as ROWS, as `rmc--measured' has them."
  (cl-loop for row in rows sum (or (and (length> row 0) (get-text-property 0 'rmc-lines row)) 1)))

(defun rmc--row-choice (row)
  "The choice that ROW of a card is of, or nil."
  (and row (length> row 0) (get-text-property (1- (length row)) 'rmc-choice row)))

(defun rmc--card-fill (rows most)
  "How many of ROWS, from the first, fit in MOST lines.  It reads no further."
  (let ((used 0))
    (cl-loop for row in rows while (<= (cl-incf used (rmc--lines (list row))) most) count t)))

(defun rmc--card-break (rows most)
  "How many of ROWS, at most MOST lines, a page takes: not a part of a choice.
Only one of more rows than a page has goes on over a page's end."
  (let* ((choice (lambda (at) (rmc--row-choice (nth at rows)))) (most (max 1 (rmc--card-fill rows most))) (at most))
    (while (and (> at 0) (funcall choice at) (eq (funcall choice at) (funcall choice (1- at)))) (cl-decf at))
    (if (> at 0) at most)))

(defun rmc--card-pages (rows most)
  "ROWS in pages of at most MOST lines, none with an empty row at its top or end.
No row is on two pages."
  (let* ((blank (lambda (row) (string-blank-p row)))
         (trim (lambda (rows) (nreverse (seq-drop-while blank (reverse (seq-drop-while blank rows))))))
         (rows (funcall trim rows)) pages)
    (while (and (cdr rows) (nthcdr (rmc--card-fill rows most) rows))
      (let ((take (rmc--card-break rows most)))
        (push (funcall trim (take take rows)) pages)
        (setq rows (seq-drop-while blank (nthcdr take rows)))))
    (nreverse (cons rows pages))))

(defun rmc--card-turns (rows most)
  "ROWS in the pages of a card of MOST lines, one to turn them if more than one."
  (if (nthcdr (rmc--card-fill rows most) rows) (rmc--card-pages rows (max 1 (1- most))) (list rows)))

(defun rmc--card-turn (page count key &optional short)
  "What says that a card shows PAGE of COUNT and that KEY, if any, turns them.
If SHORT the key stands alone."
  (let ((muted (lambda (text) (propertize text 'face 'romacs-ui-muted))))
    (concat (funcall muted (format "%d/%d" (1+ page) count))
            (and key (concat (funcall muted " · ") (propertize (key-description (vector key)) 'face 'romacs-popup-key)
                             (and (not short) (funcall muted (if (< (1+ page) count) " next" " first"))))))))

(defun rmc--card-page (pages page most key)
  "PAGE of PAGES, as `rmc--card-turns' has them, in at most MOST lines.
If there are more its number and KEY, which turns them, if any, are in the last,
which stays where the longest page has it.  A card of one line has them after
its text (`rmc--card-shown')."
  (let* ((count (length pages)) (shown (nth page pages))
         (short (floor (- (min (1- most) (apply #'max (mapcar #'rmc--lines pages))) (rmc--lines shown)))))
    (cond ((= count 1) shown)
          ((< most 2)
           (let ((blank (- (rmc--widest (apply #'append pages)) (rmc--widest shown))))
             (list (concat (car shown) (make-string (+ 2 blank) ?\s) (rmc--card-turn page count key t)))))
          (`(,@shown ,@(make-list (max 0 short) "") ,(propertize (rmc--card-turn page count key) 'rmc-turn t))))))

(defun rmc--askers (root)
  "The frames on ROOT of the question and of the prompt it was asked in.
A question with a toast of its own can have one, else nil.  Else it is in the
minibuffer's layer, if that shows."
  (let ((toast (seq-some (lambda (toast) (and (romacs-layer--question-p toast) (romacs-layer--frame-of (car toast) root)))
                         romacs-layer--toasts))
        (host (romacs--minibuffer-host root)))
    (seq-filter (lambda (frame) (and frame (frame-visible-p frame))) (list toast host))))

(defun rmc--boxes (root)
  "The boxes on ROOT of `rmc--askers', with none the middle of ROOT's top."
  (or (mapcar #'romacs-layer--box (rmc--askers root))
      (let ((middle (/ (frame-native-width root) 2)) (top (romacs-chrome-top root)))
        (list (list middle top middle top)))))

(defun rmc--card-place (question prompt room edges line rows)
  "Where a card of ROWS goes by QUESTION: (BELOW MOST . EDGE), or nil for nowhere.
It is BELOW or above EDGE, the edge of a box.  MOST is the rows it may have
there, each LINE pixels, whole ones unless that is a float, between EDGES
pixels of its own.  QUESTION and
PROMPT, one in the card's way that waits or nil, are boxes; ROOM is the (TOP
. BOTTOM) between the frame's chrome, whose end it keeps off.  QUESTION is
never covered.  Where neither side has all ROWS clear of PROMPT, the card goes
over PROMPT, where there is more room."
  (pcase-let* ((`(,_ ,top ,_ ,bottom) question) (`(,ceiling . ,floor) room)
               (`(,_ ,start ,_ ,end) (or prompt (list 0 0 0 0)))
               ;; Below a prompt under the question, else right by the question.
               (edge (if (< top start) (max bottom end) bottom))
               (least (min 2 rows))
               (fit (lambda (pixels) (/ (max 0 (- pixels edges)) line)))
               (under (lambda (edge) (funcall fit (- floor romacs-layer-margin edge rmc--card-gap))))
               (over (lambda (ceiling) (funcall fit (- top rmc--card-gap ceiling))))
               (clear-under (funcall under edge))
               (clear-over (funcall over (if (< top start) ceiling (max ceiling end))))
               (most-under (funcall under bottom))
               ;; Over the chrome for whole rows, two at most.
               (most-over (max (funcall over ceiling) (min least (floor (funcall over 0))))))
    (cond ((<= rows clear-under) `(t ,clear-under . ,edge))
          ((<= rows clear-over) `(nil ,clear-over . ,top))
          ((< (max most-under most-over) 1) nil)
          ((>= most-under most-over) `(t ,most-under . ,bottom))
          (`(nil ,most-over . ,top)))))

(defun rmc--says-p (question prompt)
  "Whether QUESTION, in rows of its own, begins with all of PROMPT."
  (let ((words (lambda (text) (replace-regexp-in-string "[ \t\n]+" "" text))))
    (string-prefix-p (funcall words prompt) (funcall words question))))

(defun rmc--parts (line)
  "LINE in parts, each (TEXT FROM . NAME), NAME if it is one, as of a file.
A name has the property `rmc-name', which can be a string: what the help says
before the name, to tell whose it is."
  (let ((at 0) parts)
    (while (< at (length line))
      (let ((end (or (next-single-property-change at 'rmc-name line) (length line))))
        (push `(,(substring line at end) ,at . ,(get-text-property at 'rmc-name line)) parts)
        (setq at end)))
    (nreverse parts)))

(defconst rmc--parts-most 1000 "More parts than a line has: a line's numbers start at a multiple of it.")

(defun rmc--number (prompt &optional rows)
  "Give each of the `rmc--parts' of PROMPT its number, in the property `rmc-part'.
What shows says by it what it is of, however it was cut and joined, and
`rmc--left-out' counts that.  Of the lines only the last that is not blank,
whose numbers are negative, and the first ROWS, or all, have them: no other can
show.  Return a copy of PROMPT."
  (let* ((prompt (copy-sequence prompt)) (last (string-match-p "[^\n]*\\'" (string-trim-right prompt))) (at 0) (line 0)
         (number (lambda (from to first step)
                   (pcase-dolist (`(,text ,start . ,_) (rmc--parts (substring prompt from to)))
                     (put-text-property (+ from start) (+ from start (length text)) 'rmc-part first prompt)
                     (cl-incf first step)))))
    (while (and (< at last) (< line (or rows last)))
      (let ((end (string-search "\n" prompt at)))
        (funcall number at end (* line rmc--parts-most) 1)
        (setq at (1+ end) line (1+ line))))
    (funcall number last (length prompt) -1 -1)
    prompt))

(defun rmc--weight (text)
  "How many characters of TEXT are no blanks."
  (length (replace-regexp-in-string "[ \t\n]+" "" text)))

(defun rmc--left-out (said prompt)
  "What SAID, a question as it shows, lacks of PROMPT, or nil: whole lines.
Of a line that lacks no more than a part of its names it is those.  SAID has the
numbers that `rmc--number' gave the characters of PROMPT."
  (let ((shown (make-hash-table)) (lines (split-string (string-trim-right prompt) "\n")) (first 0) (at 0) left)
    (while (< at (length said))
      (let ((end (or (next-single-property-change at 'rmc-part said) (length said))))
        (when-let* ((part (get-text-property at 'rmc-part said)))
          (cl-incf (gethash part shown 0) (rmc--weight (substring said at end))))
        (setq at end)))
    (while lines
      (let ((line (pop lines)))
        (unless (string-blank-p line) (push (rmc--line-left line shown (if lines first -1) (if lines 1 -1)) left))
        (cl-incf first rmc--parts-most)))
    (when-let* ((left (delq nil (nreverse left)))) (string-join left "\n"))))

(defun rmc--line-left (line shown first step)
  "What of LINE is not all SHOWN: LINE, or its names where only they are not.
SHOWN has how much shows of each part by its number, from FIRST by STEP."
  (let ((parts (rmc--parts line)) names whole)
    (pcase-dolist (`(,text ,_ . ,name) parts)
      (when (if-let* ((some (gethash first shown))) (< some (rmc--weight text)) (not (string-blank-p text))) (if name (push (if (stringp name) (concat name " " text) text) names) (setq whole t)))
      (cl-incf first step))
    (cond (whole line) (names (string-join (nreverse names) "\n")))))

(defun rmc--cut-names (question fits)
  "QUESTION with its names cut till it FITS, or nil: all the rest is said.
Before one that says whose it is the others give way, but for a few columns."
  (when-let* ((names (seq-filter #'cddr (rmc--parts question))))
    (let* ((widest (apply #'max (mapcar (lambda (name) (string-width (car name))) names))) (whose (seq-some (lambda (name) (stringp (cddr name))) names))
           (cut (lambda (width)
                  (let ((said question))
                    (pcase-dolist (`(,name ,from . ,label) (reverse names) said)
                      (pcase (romacs-truncate-middle-part name (if (or (not whose) (stringp label)) width (max (min width 9) (- width widest))))
                        (`(,start . ,end)
                         (setq said (concat (substring said 0 from) (substring name 0 start) (truncate-string-ellipsis)
                                            (substring name end) (substring said (+ from (length name)))))))))))
           (most (rmc--most (lambda (width) (funcall fits (funcall cut (max 1 width)))) (if whose (* 2 widest) widest))))
      (when (> most 0) (funcall cut most)))))

(defun rmc--saying (lines)
  "How many of LINES say something."
  (seq-count (lambda (line) (not (string-blank-p line))) lines))

(defun rmc--more (count)
  "The mark of COUNT lines left out in a list, or nil for none."
  (when (> count 0) (list (propertize (format "%s %d more" (truncate-string-ellipsis) count) 'face rmc--more-face))))

(defconst rmc--more-face '(:inherit romacs-ui-muted :weight normal) "The face of what a question leaves out.")

(defun rmc--cut-lines (lines columns rows fits)
  "As many of LINES as FITS holds for, how many more there are and the last.
The first that has no room shows its start where a row is left for that.  No
more are looked at than show in ROWS of COLUMNS.  Return nil where not even one
stays."
  (let* ((cells (* columns rows)) (middle (butlast (cdr lines))) (near (take rows middle)) (count (rmc--saying middle))
         (say (lambda (kept &optional part)
                (string-join `(,(car lines) ,@(take kept near) ,@part
                               ,@(rmc--more (- count (rmc--saying (take (if part (1+ kept) kept) near)))) ,@(last lines))
                             "\n")))
         (holds (lambda (text) (and (<= (string-width text) cells) (funcall fits text)))))
    (when (and near (funcall holds (funcall say 0)))
      (let* ((used 0) (most (cl-loop for line in near while (<= (cl-incf used (string-width line)) cells) count t))
             (kept (rmc--most (lambda (kept) (funcall holds (funcall say kept))) most 0)) (line (or (nth kept near) ""))
             (part (lambda (width)
                     (list (concat (substring line 0 (romacs--string-cut line width)) (propertize (truncate-string-ellipsis) 'face rmc--more-face)))))
             ;; Most often no row is left for any of it.
             (width (if (or (string-blank-p line) (not (funcall holds (funcall say kept (funcall part 1))))) 0
                      (rmc--most (lambda (width) (funcall holds (funcall say kept (funcall part (max 1 width))))) (min cells (1- (string-width line)))))))
        (if (> width 0) (funcall say kept (funcall part width)) (funcall say kept))))))

(defun rmc--cut-to-ends (first last more cells fits)
  "The lines FIRST and LAST, with MORE, a mark, if not nil, cut till FITS holds.
Neither is wider than CELLS.  LAST, which asks, has the room that FIRST leaves
with its least; FIRST then has what is left in its own row."
  (let* ((say (lambda (start end)
                (concat (if (>= start (string-width first)) (concat first (and more (concat " " more)))
                          (concat (substring first 0 (romacs--string-cut first start)) (or more (truncate-string-ellipsis))))
                        "\n" (rmc--cut-asking last end))))
         (most (lambda (line say) (max 1 (rmc--most (lambda (width) (funcall fits (funcall say (max 1 width)))) (min cells (string-width line))))))
         (end (funcall most last (lambda (width) (funcall say 1 width)))))
    (funcall say (funcall most first (lambda (width) (funcall say width end))) end)))

(defun rmc--cut-asking (line width)
  "LINE without its middle, in WIDTH columns, so that it says what is asked.
Its start is that, without blanks before it, and has all the room but for LINE's
last character, where the end would have less than four columns or the first
word, which can have it, is cut."
  (pcase (and (romacs--string-cut line width) (romacs-truncate-middle-part (setq line (string-trim-left line)) width))
    (`(,from . ,to)
     (let* ((dots (truncate-string-ellipsis)) (mark (or (string-match-p "[^ ] *\\'" line) (length line)))
            (room (- width (string-width dots) (string-width line mark))) (word (or (string-search " " line) (length line))))
       (cond ((and (>= (string-width line to) 4) (or (>= from word) (> (string-width line 0 word) room))) (romacs-truncate-middle line width))
             ((< room 0) dots)
             (t (concat (substring line 0 (romacs--string-cut line room)) dots (substring line mark))))))
    (_ line)))

(defun rmc--cut (question columns rows fits)
  "QUESTION, or as much of it as FITS, a predicate of a text, holds for.
That is in ROWS of COLUMNS.  Its names are cut first, if that will do.  Of lines
the first stay and the last, in one row the first alone, and of one its ends.
What it lacks is `rmc--left-out''s to say."
  (let* ((cells (* columns rows)) (lines (split-string question "\n")) (first (car lines))
         (most (lambda (text cut)
                 (funcall cut (rmc--most (lambda (width) (funcall fits (funcall cut width))) (min cells (string-width text)))))))
    (cond ((and (<= (string-width question) cells) (funcall fits question)) question)
          ((rmc--cut-names question fits))
          ((not (cdr lines)) (funcall most question (lambda (width) (romacs-truncate-middle question width))))
          ((> rows 1)
           (or (rmc--cut-lines lines columns rows fits)
               (let ((last (car (last lines))) (more (car (rmc--more (rmc--saying (butlast (cdr lines)))))))
                 (rmc--cut-to-ends first last more cells fits))))
          ((= (rmc--saying (cdr lines)) 0) (rmc--cut first columns rows fits))
          ((funcall most first (lambda (width) (concat (substring first 0 (romacs--string-cut first width)) (truncate-string-ellipsis))))))))

(defconst rmc--keys-regexp " *\\(?:([^()\n]*)\\|\\[[^][\n]*]\\)[?:]? *\\'"
  "The keys that answer a question, as the end of its prompt names them.")

(defun rmc--told-p (asked prompt &optional columns rows height)
  "Whether a toast that asks ASKED says all of PROMPT, a home directory by its `~'.
It has COLUMNS, or those of now, and with ROWS those rows and HEIGHT pixels."
  (let ((columns (or columns (caar (rmc--toast-rooms)))) (said (romacs-layer--toast-abbreviate prompt)))
    (and (or (not rows) (and (<= (string-width said) (* columns rows)) (rmc--fits-p said columns rows height)))
         (rmc--says-p (romacs-layer--toast-text asked columns (1+ (length asked))) said))))

(defun rmc--names-p (question choices)
  "Whether QUESTION, laid out, names all CHOICES, in capitals or not."
  (let ((case-fold-search t))
    (seq-every-p (lambda (choice) (string-match-p (concat "\u00a0" (regexp-quote (cadr choice))) question)) choices)))

(defun rmc--help-by (help question)
  "HELP, as in `rmc--card', without what QUESTION, laid out, says of it.
That is the choices that have a name alone, or all such for nil, one that says
its choices in its own way."
  (pcase-let ((`(,prompt ,choices . ,text) help))
    `(,prompt ,(seq-remove (lambda (choice) (and (not (caddr choice)) (or (not question) (rmc--names-p question (list choice))))) choices) . ,text)))

(defun rmc--hides-choice-p (question choices)
  "Whether QUESTION, laid out, does not say what the key of one of CHOICES does.
It does by the choice's name, but \"yes\" and \"no\" say it only of one that has
no description, and then \\`y' and \\`n' alone do too."
  (seq-some (lambda (choice)
              (if (member (cons (car choice) (downcase (cadr choice))) '((?y . "yes") (?n . "no"))) (caddr choice)
                (not (rmc--names-p question (list choice)))))
            choices))

(defun rmc--help-in-order (help question how)
  "HELP, as in `rmc--card', by QUESTION, laid out as HOW: its choices are first
where the question hides what a key does, and what is cut of its prompt after."
  (pcase help
    ((and `(,(and cut (pred stringp)) ,choices . ,text) (guard (and (not (eq how 'alone)) (rmc--hides-choice-p question choices))))
     `(nil ,choices . ,(if text (concat cut "\n\n" text) cut)))
    (_ help)))

(defun rmc--plan-by-question (help say how &optional spare)
  "Have SAY show the question as HOW, and return the plan of a card by it.
That says what is cut of HELP's prompt there, and the rest (`rmc--help-by').
A toast grows to a wider card: the two have one outline.
SPARE is as in `rmc--card-plan'."
  (let* ((by (lambda (how)
               (let ((shown (funcall say how)))
                 (rmc--card-plan (rmc--help-in-order `(,(and shown (car help) (rmc--left-out shown (car help))) . ,(cdr (rmc--help-by help shown)))
                                                     shown (or (car-safe how) how))
                                 spare))))
         (plan (funcall by how)) (wide (rmc--card-outgrows plan)))
    (if wide (funcall by (cons how wide)) plan)))

(defun rmc--card-shown (page plan &optional key)
  "What a card shows by PLAN at PAGE: (PAGES NUMBER PLAN), as `rmc--place-card'.
PLAN takes how the question is said.  That is alone by a card that has all in
one page.  By another it says its choices: their names where that leaves the
card a row, else their keys.  PLAN takes too what a card of one row leaves for
what turns its pages, which KEY does."
  (pcase-let* ((alone (funcall plan 'alone)) (`(,rows ,_ ,_ ,_ ,most . ,_) alone))
    (if (and most (not (nthcdr (rmc--card-fill rows most) rows))) (list (list rows) 0 alone)
      (let* ((how 'named) (at (funcall plan how)) (at (if (nth 4 at) at (funcall plan (setq how 'keys)))) (count (length (car at)))
             ;; Its text takes more rows then: three times as many at most.
             (at (if (or (< count 2) (>= (or (nth 4 at) 1) 2)) at
                   (funcall plan how (+ 2 (string-width (rmc--card-turn (* 3 count) (* 3 count) key t))))))
             (pages (rmc--card-turns (car at) (or (nth 4 at) 1))))
        (list pages (mod page (length pages)) at)))))

(defvar rmc--known nil
  "What was worked out for the card that is drawn now, a table, or nil.")

(defun rmc--once (key work)
  "What WORK, a function, returns: while a card is drawn it is called once for KEY."
  (if (not rmc--known) (funcall work)
    (or (gethash key rmc--known) (puthash key (funcall work) rmc--known))))

(defun rmc--draw-card (buffer)
  "Show BUFFER's `rmc--card' by the question, or hide it.
With no room for a card, nothing for it to say or an error, it is full.  The
card says what is cut of it (`rmc--card-shown')."
  (pcase-let* ((`(,help ,key ,page ,say) (buffer-local-value 'rmc--card buffer)) (stands nil) (rmc--known (make-hash-table :test 'equal))
               ;; Its text starts under the question's.
               (romacs-popup-look `((card :radius 8 :padding ,romacs-layer--toast-padding :interaction passive) . ,romacs-popup-look))
               ;; Names alone are the question's to say.
               (plan (lambda (how &optional spare) (when (or (not (eq how 'alone)) (seq-some #'caddr (cadr help))) (rmc--plan-by-question help say how spare)))))
    (unwind-protect
        (pcase-let ((`(,pages ,page ,at) (rmc--card-shown page plan key)))
          (when (car pages) (setq stands (rmc--place-card buffer at pages page))))
      (unless stands (rmc--hide-card buffer)))))

(defconst rmc--prose-most 80 "The most columns of a line that is read, not scanned.")

(defun rmc--help-rows (help question columns)
  "The rows of HELP, as in `rmc--card', by a QUESTION with room for that many
columns.  A line has COLUMNS, but one with the property `rmc-prose' no more
than the question and the other rows need, nor than `rmc--prose-most'."
  (let* ((rows (mapcar (lambda (line)
                         (if (and (length> line 0) (get-text-property 0 'rmc-prose line)) line (rmc--card-rows (list line) columns t)))
                       (rmc--help-lines help columns)))
         (present (min columns rmc--prose-most (max question (rmc--widest (apply #'append (seq-filter #'listp rows)))))))
    (mapcan (lambda (rows) (if (stringp rows) (rmc--card-rows (list rows) present t) rows)) rows)))

(defun rmc--widest (rows)
  "The columns of the widest of ROWS."
  (apply #'max 1 (mapcar #'romacs-layer--toast-width rows)))

(defun rmc--card-outgrows (plan)
  "The columns of a question's toast as wide as its card by PLAN, a
`rmc--card-plan', or nil if none asks or it is as wide."
  (let* ((root (romacs-chrome-root-frame)) (toast (rmc--asking-toast root)))
    (when toast
      (pcase-let ((`(,start ,_ ,end ,_) (romacs-layer--box toast)))
        (when (> (nth 2 plan) (- end start))
          (1- (/ (- (nth 2 plan) (* 2 (romacs-popup-padding 'card))) (frame-char-width root))))))))

(defun rmc--asking-toast (root)
  "The frame of the toast on ROOT that asks, or nil if a minibuffer or none does."
  (let ((asker (car (rmc--askers root)))) (and (not (eq asker (romacs--minibuffer-host root))) asker)))

(defun rmc--card-columns (root columns)
  "The most columns of a card's text on ROOT, by a question of COLUMNS.
A toast can be as wide as its card, and a prompt's box keeps its width."
  (cond ((rmc--asking-toast root) (min (car (romacs-popup-room 'card)) (nth 4 (romacs-layer--toast-area))))
        ((rmc--askers root) columns)
        ((car (romacs-popup-room 'card)))))

(defun rmc--card-plan (help &optional spare)
  "Where a card with HELP, as in `rmc--card', goes: (ROWS LEFT WIDTH . PLACE).
It is at least as wide as the question, and ends where that does in a corner,
if that leaves it the margin at the frame's left.
PLACE is `rmc--card-place''s.  Its text leaves SPARE columns, if not nil."
  (pcase-let*
      ((root (romacs-chrome-root-frame)) (cw (frame-char-width root))
       (edges (* 2 (romacs-popup-padding 'card)))
       (`(,(and question `(,start ,_ ,end ,_)) ,prompt) (rmc--boxes root))
       (host (romacs--minibuffer-host root)) (toast (rmc--asking-toast root))
       ;; A window's last column is its continuation glyph's.
       (columns (1- (/ (- end start edges) cw))) (spare (or spare 0))
       (most (max 1 (- (rmc--card-columns root columns) spare))) (line (frame-char-height root))
       (rows (rmc--once (list 'rows help columns most line) (lambda () (rmc--measured (rmc--help-rows help (max 1 (- columns spare)) most) line))))
       (room (cons (romacs-chrome-top root) (romacs-chrome-bottom root host)))
       (width (max (- end start) (+ edges (* cw (+ 1 spare (rmc--widest rows))))))
       (left (max (min start romacs-layer-margin)
                  (min (/ (- (+ start end) width) 2)
                       (- (if toast end (max end (- (frame-native-width root) romacs-layer-margin))) width))))
       (prompt (and prompt (< left (nth 2 prompt)) (< (car prompt) (+ left width)) prompt)))
    `(,rows ,left ,width . ,(rmc--card-place question prompt room (+ edges rmc--card-air) (float (frame-char-height root)) (rmc--lines rows)))))

(defconst rmc--refusal (propertize "not a choice" 'face '(:inherit warning :weight normal))
  "What a question says to a key that answers nothing.")

(declare-function romacs-icon "romacs-icons-roles" (name &optional face))

(defconst rmc--sign-room 2
  "The columns of a refusal's mark: a blank and its own.")

(defconst rmc--refusal-room (+ rmc--sign-room 1 (length rmc--refusal)) "Those of its mark and words.")

(defun rmc--cursor (question)
  "Where the text cursor stands in QUESTION, as `rmc--question' has it."
  (text-property-not-all 0 (length question) 'cursor nil question))

(defun rmc--refuse (question refused &optional typed columns)
  "QUESTION, as `rmc--question' has it, without the room at its end.
If REFUSED it ends in a mark and what that means, if the room beside TYPED, an
answer's text, holds both.  Else in the mark alone, or in neither if REFUSED is
`foot': a card has them.  With TYPED the row has COLUMNS."
  (let* ((cursor (rmc--cursor question)) (end (max (1+ cursor) (length (string-trim-right question " +"))))
         (room (- (length question) end (string-width (or typed ""))))
         (row (lambda () (concat (substring question 0 cursor) typed (substring question cursor end))))
         ;; Without a blank to spare, as in a draft's later rows, the mark is by the text.
         (free (if columns (- columns (rmc--widest (last (split-string (funcall row) "\n")))) (- (length question) end))))
    (concat (substring question 0 end)
            (and refused (or (>= room rmc--refusal-room) (not (eq refused 'foot)))
                 (if (>= room rmc--refusal-room) (rmc--refusal-said)
                   (concat (and (>= free rmc--sign-room) (propertize " " 'rmc-gap t)) (rmc--refusal-mark)))))))

(defun rmc--refusal-mark () "The mark of a refused key." (romacs-icon 'agent-failed '(:inherit warning :weight normal)))
(defun rmc--refusal-said () "That mark and what it means."
  (concat (propertize " " 'rmc-gap t) (rmc--refusal-mark) " " rmc--refusal))

(defun rmc--at-edge (text)
  "TEXT, with the refusal it ends in, if any, at its window's far edge.
It is for the current buffer, in the font of that."
  (when-let* ((gap (text-property-any 0 (length text) 'rmc-gap t text)) (end (next-single-property-change gap 'rmc-gap text)))
    ;; Off a layer's last column, its continuation glyph's.
    (let ((width (string-pixel-width (concat (substring text end) " ") (current-buffer))))
      (put-text-property gap end 'display `(space :align-to (- right (,width))) text)))
  text)

(defun rmc--card-foot (card)
  "Where CARD, a buffer or nil, turns its pages in a row with room for a refusal."
  (when-let* ((window (and card (get-buffer-window card t))) (end (with-current-buffer card (point-max)))
              (turn (text-property-any 1 end 'rmc-turn t card)))
    ;; One blank parts them at least: more where there is room, off the last column.
    (and (>= (window-body-width window) (+ (- end turn) rmc--refusal-room 1)) turn)))

(defun rmc--refuse-in-card (said card)
  "End the foot of CARD (`rmc--card-foot') in a refusal, unless SAID does."
  (when card (with-current-buffer card (remove-overlays nil nil 'evaporate t)))
  (when-let* ((turn (and (not (string-suffix-p rmc--refusal said)) (rmc--card-foot card))))
    (with-current-buffer card
      (let ((over (make-overlay turn (point-max) nil nil t)))
        (overlay-put over 'evaporate t)
        (overlay-put over 'after-string (rmc--at-edge (rmc--refusal-said)))))))

(defun rmc--place-card (buffer plan pages page)
  "Show PAGE of PAGES in BUFFER's card where PLAN, a `rmc--card-plan', says.
The question is over its edge (`rmc--card-gap').  Return its frame, or nil
where there is no room."
  (pcase-let* ((key (nth 1 (buffer-local-value 'rmc--card buffer)))
               (`(,_ ,left ,width ,below ,most . ,edge) plan) (rows (and most (rmc--card-page pages page most key)))
               (root (romacs-chrome-root-frame)) (cw (frame-char-width root)) (ch (frame-char-height root))
               (edges (* 2 (romacs-popup-padding 'card))))
    (when most
      (with-current-buffer buffer
        (let ((inhibit-read-only t)) (erase-buffer) (insert (string-join rows "\n")) (goto-char (point-min))))
      (let* ((height (+ rmc--card-air (romacs-layer--painted-height rows)))
             (free (- (if below (- (romacs-chrome-bottom root (romacs--minibuffer-host root)) romacs-layer-margin edge)
                        (- edge (romacs-chrome-top root)))
                      rmc--card-gap edges height))
             (air (if (cdr pages) (max 0 (min free rmc--card-turn-air)) 0)))
        (cl-incf height air)
        (with-current-buffer buffer
          (with-silent-modifications
            (put-text-property (point-min) (point-max) 'romacs-block `(romacs-block :pad (0 ,(if below rmc--card-air 0) 0 ,(if below 0 rmc--card-air))))
            (when (> air 0)
              (let ((turn (save-excursion (goto-char (point-max)) (pos-bol))))
                (put-text-property (point-min) turn 'romacs-block `(romacs-block :pad (0 ,(if below rmc--card-air 0) 0 0)))
                (put-text-property turn (point-max) 'romacs-block `(romacs-block :id turn :pad (0 ,air 0 ,(if below 0 rmc--card-air))))))))
        (prog1 (romacs-popup-show 'card buffer :columns (/ (- width edges) (float cw)) :lines (/ height (float ch))
                                  :anchor (cons (romacs-popup-clear-drawers root left width)
                                                (if below (+ edge rmc--card-gap) (- edge rmc--card-gap edges height))))
          (when-let* ((asker (car (rmc--askers root)))) (raise-frame asker)))))))

(defun rmc--hide-card (buffer)
  "Show the keys of BUFFER's question with it again, and hide its card."
  (unwind-protect
      (when-let* ((card (buffer-local-value 'rmc--card buffer))) (funcall (nth 3 card) 'full))
    (romacs-popup-hide buffer)))

(defun rmc--close-card (buffer)
  "Remove BUFFER, a card's: its question is answered, and nothing says it again."
  (with-current-buffer buffer (setq rmc--card nil))
  ;; Asked until its card has gone: the toasts that kept off it move back.
  (when (rmc--card-p)
    (let ((romacs-layer--question (or romacs-layer--question t))) (romacs-popup-hide buffer)))
  (let ((kill-buffer-quit-windows t)) (kill-buffer buffer)))

(defvar rmc--asking nil
  "The questions that wait for an answer, the innermost first.
Each is a function that puts its card away until its own read goes on, or with
an argument says its question again as it now stands.")

(defvar rmc--after nil
  "What each question that waits has to call after it, the innermost first.
Each is (ASKER DEPTH . FUNCTIONS): ASKER is the question's in `rmc--asking', and
DEPTH the `recursion-depth' it was asked at.")

(defvar rmc--edit-said nil
  "What the recursive edit of a question says of its end, while in it.")

(defun rmc--under-p (asker)
  "Whether a question is asked over that of ASKER, one of `rmc--asking'."
  (and (memq asker rmc--asking) (not (eq asker (car rmc--asking)))))

(defun rmc--look-again (askers)
  "Have the first of ASKERS say its question as it now stands.
No error of its drawing is one of the question over it, and a quit waits."
  (when askers
    (let ((inhibit-quit t)) (with-demoted-errors "Question: %S" (funcall (car askers) t)))))

(defun rmc--make-way (&optional _ by-key &rest watched)
  "Put away the card of the question that waits: something else asks now.
What asks for a key binds `cursor-in-echo-area': WATCHED, that it is BY-KEY.
No error of the drawing of that question is one of what asks."
  (when (and rmc--asking (or by-key (not watched)))
    (with-demoted-errors "Question: %S" (funcall (car rmc--asking)))))

(defun rmc--follow-question (draw hide)
  "Call DRAW when the room of the question changes and HIDE as another asks.
A menu under it is dim meanwhile.  Return a function that ends that, and
returns what `rmc-after-question' has for this question."
  (let* ((root (romacs-chrome-root-frame))
         ;; After the question's own layer has moved.
         (follow (lambda (frame) (when (eq frame root) (run-at-time 0 nil draw))))
         ;; Before the hooks: were it to fail, none would stay.
         (undim (romacs-popup-dim-menus)))
    (add-hook 'window-size-change-functions follow)
    (add-hook 'text-scale-mode-hook draw)
    (add-hook 'minibuffer-setup-hook #'rmc--make-way)
    (add-variable-watcher 'cursor-in-echo-area #'rmc--make-way)
    (push hide rmc--asking)
    (push (list hide (recursion-depth)) rmc--after)
    (lambda ()
      (setq rmc--asking (delq hide rmc--asking))
      (funcall undim)
      (remove-hook 'window-size-change-functions follow)
      (remove-hook 'text-scale-mode-hook draw)
      (unless rmc--asking
        (remove-hook 'minibuffer-setup-hook #'rmc--make-way)
        (remove-variable-watcher 'cursor-in-echo-area #'rmc--make-way))
      (let ((mine (assq hide rmc--after)))
        (setq rmc--after (delq mine rmc--after))
        (cddr mine)))))

(defun rmc-after-question (function)
  "Call FUNCTION once the question that asks now has ended, however it does.
Return nil where none asks here: a prompt or an edit begun under a question is
not of it, but for the minibuffer that reads its answer."
  (when-let* ((question (car rmc--after)) ((<= 0 (- (recursion-depth) (cadr question)) 1)))
    (push function (cddr question))))

(defun rmc--tell-question ()
  "Have what else is on the screen know whether a question has the next key.
No error of it is one of the question, or keeps it from the others."
  (run-hook-wrapped 'romacs-layer-question-hook #'rmc--tell))

(defun rmc--tell (function)
  "Call FUNCTION, whose error is not the question's, and return nil."
  (with-demoted-errors "Question: %S" (with-local-quit (funcall function)))
  nil)

(defun rmc--while-asking (draw hide ask done)
  "Call ASK while DRAW and HIDE follow its question, and DONE after.
However ASK ends, or the drawing of the question under it, nothing of it stays."
  (let ((end #'ignore) (layers (rmc--card-p)) (edit rmc--edit-said))
    (unwind-protect
        (progn
          (when layers
            (let ((inhibit-quit t)) (setq end (rmc--follow-question draw hide)))
            (rmc--look-again (cdr rmc--asking))
            ;; Of the question before: this one has other keys.
            (when edit (romacs-layer-toast-hide-text edit)))
          (let ((rmc--edit-said nil)) (funcall ask)))
      (let* ((inhibit-quit t) (after (funcall end)))
        (unwind-protect (funcall done)
          (when layers (rmc--look-again rmc--asking))
          (when (and layers edit) (message "%s" edit))
          (mapc #'rmc--tell after)
          (when layers (rmc--tell-question)))))))

(defun rmc--show-card (buffer help key say turn)
  "Show HELP in BUFFER's card by the question, and return its frame if it stands.
KEY turns the pages: with TURN, the one after the page that shows.  HELP and
SAY are as in `rmc--card'."
  (with-current-buffer buffer
    (unless rmc--card
      ;; One colour for the keys of a floater, those in a caller's text too.
      (setq-local mode-line-format nil header-line-format nil cursor-type nil truncate-lines t nobreak-char-display nil
                  face-remapping-alist '((help-key-binding romacs-popup-key)))
      (add-hook 'kill-buffer-hook (lambda () (rmc--hide-card buffer)) nil t))
    (setq rmc--card (list help key (cond ((not (romacs-popup-kind-p 'card buffer)) 0)
                                         (turn (1+ (nth 2 rmc--card)))
                                         (t (nth 2 rmc--card)))
                          say)))
  (rmc--draw-card buffer))

(provide 'rmc-card)

;;; rmc-card.el ends here
