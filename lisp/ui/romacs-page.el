;;; romacs-page.el --- A screen written as a list of what is on it  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A page is a screen like Mail's home.  Its author says what is on it, in
;; sections of items, and no width, column or colour:
;;
;;   (romacs-page-show
;;    (list (romacs-page-section 'search nil 'field
;;            (list (romacs-page-item '(search) "Search mail")))
;;          (romacs-page-section 'tags "Tags" 'chips
;;            (list (romacs-page-item "tag:travel" "travel" :note "41")))))
;;
;; `romacs-page-replace' changes one section alone.  The kinds are
;;
;;   `field'  something to search with, and quiet lines under it
;;   `chips'  items as wide as their words, many to a line
;;   `rows'   an item a line, in one card, its note at the right edge
;;
;; The buffer's text is the one record of the page, and the same whatever
;; windows show it: the display wraps it and aligns it in each.  An item is
;; known by its section's key and its own ID, and what is selected is the one
;; at point.  A mode turns on `romacs-page-mode', which has the keys, and sets
;; `romacs-page-open-function', which is called with an item's action.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-icons-roles)
(require 'romacs-list-select)
(require 'romacs-ui-card)
(require 'romacs-ui-faces)
(require 'romacs-working)

;;;; What an author writes

(cl-defstruct (romacs-page-item
               (:constructor romacs-page-item (id text &key (action id) icon note tone state key help))
               (:copier nil))
  "Something on a page: TEXT, which ID names in its section.
ACTION, by default ID, is what opening it gives `romacs-page-open-function',
and nil for something to read.  ICON is a text before it, NOTE a quiet one
after it, KEY the keys that open it too and HELP what the mouse is told.
TONE is `strong' for what waits, `accent' or nil.  STATE is `running' or
`failed', and its NOTE says which, or `pending' for what is not known yet: a
dash is in the place of NOTE, the last that was known, then."
  id text action icon note tone state key help)

(cl-defstruct (romacs-page-section
               (:constructor romacs-page-section (key title kind items &key count more empty))
               (:copier nil))
  "ITEMS under TITLE, or none if nil, drawn as KIND: `field', `chips' or `rows'.
KEY, a symbol, names it on its page.  Of COUNT items, more than there are
here, a last one says how many are left, and its action is MORE.  EMPTY is
what it says without items, by default that there are none, or t when they are
not known yet: it is always drawn, so that it has a place to be written in."
  key title kind items count more empty)

;;;; How it is drawn

(defconst romacs-page--line-items 64 "The most chips on a line of the buffer.")
(defconst romacs-page--line-bytes 4096 "The most bytes of chips on a line of the buffer.")

(defvar-keymap romacs-page-field-map
  :doc "Keys of the mouse on a page's field, which takes no selection."
  "<down-mouse-1>" #'ignore
  "<mouse-1>" #'romacs-page-open-clicked)

(defun romacs-page--styled (text face)
  "TEXT in FACE where it has none of its own."
  (let ((text (copy-sequence text)))
    (when face (add-face-text-property 0 (length text) face t text))
    text))

(defun romacs-page--title (item)
  "The text of ITEM, with what comes before it."
  (let ((icon (romacs-page-item-icon item)))
    (concat (if (member icon '(nil "")) "" (concat icon " "))
            (propertize (romacs-page--styled (romacs-page-item-text item)
                                             (pcase (romacs-page-item-tone item)
                                               ('strong 'bold) ('accent '(bold romacs-ui-accent))))
                        'romacs-page-part 'text))))

(defun romacs-page--state (item)
  "The sign of ITEM's state, or \"\"."
  (pcase (romacs-page-item-state item)
    ('running (concat (romacs-working-mark 4) " "))
    ('failed (concat (or (romacs-icon 'error 'romacs-ui-error) (propertize "!" 'face 'romacs-ui-error)) " "))
    (_ "")))

(defun romacs-page--waiting (note)
  "What stands for NOTE while that is not known: a dash, as wide."
  (string-pad "–" (string-width note) nil t))

(defun romacs-page--note (item)
  "The note of ITEM after the sign of its state, or \"\"."
  (concat (romacs-page--state item)
          (if-let* ((note (romacs-page-item-note item))
                    (note (if (eq (romacs-page-item-state item) 'pending) (romacs-page--waiting note) note)))
              (propertize (romacs-page--styled note (pcase (list (romacs-page-item-state item) (romacs-page-item-tone item))
                                                      ('(running nil) 'romacs-working-running) ('(failed nil) 'romacs-ui-error)
                                                      ('(nil strong) 'bold) (_ 'romacs-ui-muted)))
                          'romacs-page-part 'note)
            "")))

(defvar-local romacs-page--unit 1
  "How wide a column of the text is, to `:align-to' in the page's lines.
Its columns are the frame's: a zoomed text has others, in pixels.")
(put 'romacs-page--unit 'risky-local-variable t)

(defvar-local romacs-page--growth 0
  "What a row's text stands in from its box besides, at both sides: a box's
room is in pixels, and a zoomed text needs more.")
(put 'romacs-page--growth 'risky-local-variable t)

(defun romacs-page--zoomed ()
  "Take up the size the text has now."
  (let ((width (and (bound-and-true-p text-scale-mode) (default-font-width))))
    (setq romacs-page--unit (if width (list width) 1)
          romacs-page--growth (if width (list (max 0 (- width (frame-char-width)))) 0))))

(defun romacs-page--with-note (title note &optional growth)
  "TITLE, and NOTE, which ends the line, at the right edge, less GROWTH.
One that is too long comes a space after it, and wraps."
  (if (equal note "\n") (concat title note)
    (concat title " " (propertize "· " 'display `(space :align-to (- right (,(string-width note) . romacs-page--unit) ,@(and growth (list growth))))) note)))

(defun romacs-page--live (text item)
  "TEXT, what of ITEM can be opened, with what the mouse is told."
  (if-let* ((action (romacs-page-item-action item)))
      (propertize text 'romacs-page-action action 'mouse-face 'highlight 'pointer 'hand
                  'help-echo (romacs-page-item-help item))
    text))

(defun romacs-page--row (item key column)
  "ITEM as a row of the card of the section KEY, its keys at COLUMN.
Each row has a box of its own, for a selection to lie in the card."
  (let ((keys (romacs-page-item-key item)) (title (romacs-page--title item)) (stand '(space :width romacs-page--growth)))
    (propertize (romacs-page--with-note
                 (if (member keys '(nil "")) title
                   (concat title (make-string (- column (string-width title)) ?\s)
                           (romacs-page--styled keys 'romacs-ui-caption-key)))
                 (concat (romacs-page--note item) "\n") 'romacs-page--growth)
                'romacs-block (romacs-ui-inner-row (list key (romacs-page-item-id item))) 'line-prefix stand 'wrap-prefix stand
                'romacs-page-stop (and (romacs-page-item-action item) 'row))))

(defun romacs-page--rows (items key)
  "ITEMS as the rows of one card, the section KEY's.
Their keys are in one column, after the longest name."
  (let ((column (+ 3 (seq-max (mapcar (lambda (item) (string-width (romacs-page--title item))) items)))))
    (mapcar (lambda (item)
              (romacs-ui-block (romacs-ui-on-block (romacs-page--live (romacs-page--row item key column) item)
                                                   (romacs-ui-rows-card (list 'card key)))
                               :id (list 'margin key) :pad (cons (romacs-ui-space 'l) 0)))
            items)))

(defun romacs-page--unbroken (text)
  "TEXT, in which no line breaks."
  (subst-char-in-string ?\s ?\N{NO-BREAK SPACE} text))

(defun romacs-page--chip (item)
  "ITEM as a chip, which no line breaks inside: a plain text if only to read."
  (let* ((note (romacs-page--note item))
         (text (concat (romacs-page--title item) (if (string-empty-p note) "" (concat " " note)))))
    (if (not (or (romacs-page-item-action item) (eq (romacs-page-item-state item) 'pending))) text
      ;; In a multibyte text: else it would put a byte there.
      (propertize (romacs-page--unbroken (concat "\N{NO-BREAK SPACE}" text "\N{NO-BREAK SPACE}"))
                  'romacs-block (romacs-ui-item-chip (romacs-page-item-id item) 'romacs-ui-surface)
                  'romacs-page-stop (and (romacs-page-item-action item) 'chip)))))

(defun romacs-page--chip-bytes (item chip)
  "The bytes to count for CHIP, which shows ITEM, and what parts it from the
next: as many whether its note is known or not, so that lines end alike."
  (let* ((note (or (romacs-page-item-note item) ""))
         (known (string-bytes note)) (waiting (string-bytes (romacs-page--unbroken (romacs-page--waiting note)))))
    (+ 1 (string-bytes chip)
       (max 0 (if (eq (romacs-page-item-state item) 'pending) (- known waiting) (- waiting known))))))

(defun romacs-page--chips (items key)
  "ITEMS as chips of the section KEY, many to a line of the buffer.
A line that is too long costs each key more: it ends after some."
  (let ((count 0) (bytes 0))
    (cl-loop for ((chip . size) . more) on (mapcar (lambda (item)
                                                     (let ((chip (romacs-page--live (romacs-page--chip item) item)))
                                                       (cons chip (romacs-page--chip-bytes item chip))))
                                                   items)
             collect (let ((ends (progn (cl-incf count)
                                        (cl-incf bytes size)
                                        (or (null more) (= count romacs-page--line-items)
                                            (> (+ bytes (cdar more)) romacs-page--line-bytes)))))
                       (when ends (setq count 0 bytes 0))
                       (romacs-ui-block (concat chip (if ends "\n" " "))
                                        :id (list 'chips key) :pad (cons (romacs-ui-space 'l) 0))))))

(defun romacs-page--field (items key)
  "The first of ITEMS as the field of the section KEY, the others as quiet
lines under it."
  (let* ((l (romacs-ui-space 'l)) (item (car items)) (icon (or (romacs-icon 'search 'romacs-ui-accent) "/")))
    (cl-flet ((quiet (item)
                (romacs-ui-block
                 (romacs-page--live (romacs-page--styled (concat (romacs-page--state item) (romacs-page--title item) "\n") 'romacs-ui-caption)
                                    item)
                 :id (list 'quiet key) :pad (list l (romacs-ui-space 's) l 0))))
      (cons (romacs-ui-field
             (propertize (romacs-page--live
                          (concat icon "  "
                                  (romacs-page--with-note (romacs-page--styled (romacs-page--title item) 'romacs-ui-muted)
                                                          (concat (romacs-page--note item) "\n")))
                          item)
                         'keymap romacs-page-field-map)
             (list 'field key) (list l l l 0))
            (mapcar #'quiet (cdr items))))))

(defun romacs-page--heading (section)
  "The heading of SECTION, a list of its line, or nil when it has no title."
  (when-let* ((title (romacs-page-section-title section)))
    (list (romacs-ui-block (concat (propertize title 'face 'romacs-ui-heading) "\n")
                           :id (list 'heading (romacs-page-section-key section))
                           :pad (mapcar #'romacs-ui-space '(l xl l s))))))

(defun romacs-page--items (section)
  "The items SECTION is drawn with: one says how many more there are, that
there is none, or that it is not known."
  (pcase-let (((cl-struct romacs-page-section items count more empty) section))
    (let ((left (- (or count 0) (length items))))
      (cond ((null items)
             (list (romacs-page-item '(empty) (romacs-page--styled (if (eq empty t) "…" (or empty "None")) 'romacs-ui-muted)
                                     :action nil :state (and (eq empty t) 'pending))))
            ((and more (> left 0)) (append items (list (romacs-page-item '(more) (format "+%d more" left) :action more))))
            (t items)))))

(defun romacs-page--drawn (section)
  "SECTION as texts, its heading's and one of each item, named by the property
`romacs-page-item': (KEY) and (KEY ID)."
  (let* ((key (romacs-page-section-key section)) (items (romacs-page--items section)) (seen (make-hash-table :test #'equal))
         (draw (pcase (romacs-page-section-kind section)
                 ('field #'romacs-page--field) ('chips #'romacs-page--chips) ('rows #'romacs-page--rows)
                 (kind (error "Unknown kind of section: %S" kind)))))
    (dolist (item items)
      (let ((id (romacs-page-item-id item)))
        (when (gethash id seen) (error "Two items of the section %S are %S" key id))
        (puthash id t seen)))
    (nconc (mapcar (lambda (text) (propertize text 'romacs-page-section key 'romacs-page-item (list key)))
                   (romacs-page--heading section))
           (cl-mapcar (lambda (item text)
                        (propertize text 'romacs-page-section key 'romacs-page-item (list key (romacs-page-item-id item))))
                      items (funcall draw items key)))))

;;;; Writing what changed

(defun romacs-page--same (a b from-end)
  "How many characters A and B have in common, properties too, at the start or
FROM-END."
  (let ((low 0) (high (min (length a) (length b))))
    (while (< low high)
      (let ((n (ceiling (+ low high) 2)))
        (if (if from-end (equal-including-properties (substring a (- (length a) n)) (substring b (- (length b) n)))
              (equal-including-properties (substring a 0 n) (substring b 0 n)))
            (setq low n)
          (setq high (1- n)))))
    low))

(defun romacs-page--end (at)
  "Where the item of the text AT ends."
  (or (next-single-property-change at 'romacs-page-item) (point-max)))

(defun romacs-page--start (at)
  "Where the item of the text AT starts."
  (or (previous-single-property-change (1+ at) 'romacs-page-item) (point-min)))

(defun romacs-page--renew (new)
  "Have the item at point say NEW, writing what differs, and go to its end."
  (let* ((beg (point)) (old (buffer-substring beg (romacs-page--end beg))))
    ;; Its name stays the very same, as a run of it is one item.
    (put-text-property 0 (length new) 'romacs-page-item (get-text-property beg 'romacs-page-item) new)
    (unless (equal-including-properties old new)
      (let* ((head (romacs-page--same old new nil))
             (tail (min (romacs-page--same old new t) (- (min (length old) (length new)) head))))
        (goto-char (+ beg head))
        (delete-region (point) (- (+ beg (length old)) tail))
        (insert (substring new head (- (length new) tail)))))
    (goto-char (+ beg (length new)))))

(defun romacs-page--write (beg end texts)
  "Have BEG to END, whole items, say TEXTS, and return where they end.
An item that stays is changed where it differs alone.  Others come and go
in their places."
  (let ((left (make-hash-table :test #'equal)) (end (copy-marker end t)))
    (cl-flet ((name (text) (get-text-property 0 'romacs-page-item text))
              (here () (and (< (point) end) (get-text-property (point) 'romacs-page-item))))
      (dolist (text texts) (puthash (name text) t left))
      (goto-char beg)
      (dolist (text texts)
        ;; What is no more goes, and what was written before its turn came.
        (while (and (< (point) end) (not (gethash (here) left)))
          (delete-region (point) (min end (romacs-page--end (point)))))
        (if (equal (here) (name text)) (romacs-page--renew text) (insert text))
        (remhash (name text) left))
      (delete-region (point) end)
      (set-marker end nil)
      (point))))

(defvar-local romacs-page--torn nil
  "What was not put back, (BEG END . TEXT), as a second quit stopped even that,
or nil: markers around what should say TEXT.")

(defun romacs-page--rewrite (beg end texts)
  "Have BEG to END say TEXTS (`romacs-page--write'), or, when a quit or an
error stops that, what they said before.  What was written is undone alone:
markers and overlays in the rest stay where they are."
  (let* ((torn (cons (copy-marker beg) (cons (copy-marker end t) (buffer-substring beg end)))) (done nil)
         ;; The edits of this write alone, and all: none may be forgotten.
         (buffer-undo-list nil) (edits (prepare-change-group))
         (undo-limit most-positive-fixnum) (undo-strong-limit most-positive-fixnum) (undo-outer-limit nil))
    (unwind-protect (prog1 (romacs-page--write beg end texts) (setq done t))
      ;; What is told of changes may be what failed.
      (let ((inhibit-quit t) (inhibit-modification-hooks t) (before romacs-page--torn))
        (unless done
          ;; A forced quit does not heed `inhibit-quit'.
          (unless before (setq romacs-page--torn torn))
          (cancel-change-group edits)
          (setq romacs-page--torn before))
        (set-marker (car torn) nil)
        (set-marker (cadr torn) nil)))))

(defun romacs-page--items-of (text)
  "TEXT, of whole items, as the texts of each."
  (let ((at 0))
    (cl-loop while (< at (length text))
             collect (substring text at (setq at (or (next-single-property-change at 'romacs-page-item text) (length text)))))))

(defvar-local romacs-page--starts nil
  "Where sections were found last, ((KEY . MARKER) ...): a hint, as the text
says where they are, but reading it to there costs all that is before.")

(defun romacs-page--starts-at (at key)
  "Whether the section KEY starts AT."
  (and (<= (point-min) at) (< at (point-max)) (eq (get-text-property at 'romacs-page-section) key)
       (or (= at (point-min)) (not (eq (get-text-property (1- at) 'romacs-page-section) key)))))

(defun romacs-page--section (key)
  "Where the section KEY is, (BEG . END), or nil."
  (let* ((hint (alist-get key romacs-page--starts))
         (beg (if (and hint (romacs-page--starts-at hint key)) (marker-position hint)
                (text-property-any (point-min) (point-max) 'romacs-page-section key))))
    (when beg
      (if hint (set-marker hint beg) (push (cons key (copy-marker beg t)) romacs-page--starts))
      (cons beg (or (next-single-property-change beg 'romacs-page-section) (point-max))))))

(defun romacs-page--find (name)
  "Where the item NAME, (KEY ID), starts, or nil."
  (when-let* ((section (romacs-page--section (car name))))
    (let ((at (car section)))
      (while (and (< at (cdr section)) (not (equal (get-text-property at 'romacs-page-item) name)))
        (setq at (romacs-page--end at)))
      (and (< at (cdr section)) at))))

(defun romacs-page--place (at)
  "What names the place AT when all is written anew: (NAME . OFFSET), or nil."
  (when-let* ((at (min at (1- (point-max)))) ((>= at (point-min))) (name (get-text-property at 'romacs-page-item)))
    (cons name (- at (romacs-page--start at)))))

(defun romacs-page--back (place at beg end)
  "Where PLACE is, now that BEG to END were written, or AT, where its text
went, or by that the last item of its section when that ends there."
  (pcase place
    ('end end)
    (`((,key . ,id) . ,offset)
     (if-let* ((start (romacs-page--find (cons key id))))
         (min (+ start offset) (1- (romacs-page--end start)))
       (if (and (> at beg) (not (eq (get-text-property at 'romacs-page-section) key))
                (eq (get-text-property (1- at) 'romacs-page-section) key))
           (romacs-page--start (1- at))
         at)))))

(defun romacs-page--change-at (beg end texts)
  "Have BEG to END, whole sections, say TEXTS, all of them or none.
Point, and point and the start of each window that shows the page, stay on
their items.  Those that are outside of BEG to END move as text does."
  (cl-flet ((place (at) (cond ((< at beg) nil) ((or (< at end) (= at end (point-max))) (romacs-page--place at))
                              ;; What follows starts there, and stays with it.
                              ((= at end) 'end))))
    (let ((here (place (point))) (inhibit-read-only t)
          (views (mapcar (lambda (window) (list window (place (window-point window)) (place (window-start window))))
                         (get-buffer-window-list nil nil t))))
      (unwind-protect (setq end (save-excursion (romacs-page--rewrite beg end texts)))
        (let ((inhibit-quit t))
          (when here (goto-char (romacs-page--back here (point) beg end)))
          (pcase-dolist (`(,window ,point ,start) views)
            (when point (set-window-point window (romacs-page--back point (window-point window) beg end)))
            (when start (set-window-start window (romacs-page--back start (window-start window) beg end) t)))
          (set-buffer-modified-p nil))))))

(defun romacs-page-shown-p ()
  "Whether the text is a page's.  Who writes something else in its place, as
why it cannot be read, leaves none of it."
  (save-restriction
    (widen)
    (and (< (point-min) (point-max)) (get-text-property (point-min) 'romacs-page-section) t)))

(defun romacs-page--mend ()
  "Put back what a second quit left torn, unless that is gone since."
  (pcase romacs-page--torn
    (`(,beg ,end . ,text)
     (when (romacs-page-shown-p)
       (romacs-page--change-at (marker-position beg) (marker-position end) (romacs-page--items-of text)))
     (set-marker beg nil)
     (set-marker end nil)
     (setq romacs-page--torn nil))))

(defun romacs-page--change (texts &optional key)
  "Have the section KEY, or the whole page without one, say TEXTS.
Where no page is shown a section waits for all of it.  A page that is narrowed
is written all the same, and stays so."
  (unwind-protect
      (save-restriction
        (widen)
        (romacs-page--mend)
        (when (or (not key) (romacs-page-shown-p))
          (let ((at (if key (romacs-page--section key) (cons (point-min) (point-max)))))
            (unless at (error "The page has no section %S" key))
            (romacs-page--change-at (car at) (cdr at) texts))))
    (romacs-list-highlight)))

(defun romacs-page-show (sections)
  "Have the current buffer show the page of SECTIONS, those that are not nil.
A page shown for the first time has its first item selected."
  (let ((texts (mapcan #'romacs-page--drawn (remq nil sections)))
        (fresh (save-restriction (widen) (not (text-property-not-all (point-min) (point-max) 'romacs-page-section nil)))))
    (romacs-page--change texts)
    (when fresh
      (goto-char (or (romacs-page--stop-after (point-min)) (point-min)))
      (dolist (window (get-buffer-window-list nil nil t))
        (set-window-point window (point))
        (set-window-start window (point-min) t))
      (romacs-list-highlight))))

(defun romacs-page-replace (section)
  "Have the page show SECTION in place of its section of that key, alone.
Nothing happens before `romacs-page-show', or once another text took the
page's place (`romacs-page-shown-p'): show the whole page then."
  (romacs-page--change (romacs-page--drawn section) (romacs-page-section-key section)))

;;;; What is selected

(defun romacs-page--stop-after (at)
  "The first item to stop at from AT on, or nil."
  (text-property-not-all at (point-max) 'romacs-page-stop nil))

(defun romacs-page--stop-before (at)
  "The start of the last item to stop at that is before AT, or nil."
  (let ((end (cond ((= at (point-min)) nil) ((get-text-property (1- at) 'romacs-page-stop) at)
                   (t (previous-single-property-change at 'romacs-page-stop)))))
    (and end (> end (point-min)) (romacs-page--start (1- end)))))

(defun romacs-page-selected ()
  "The start of the selected item: the one at point, else the next to stop at,
else the last, or nil on a page without any.  It is stored nowhere."
  (cond ((get-text-property (point) 'romacs-page-stop) (romacs-page--start (point)))
        ((romacs-page--stop-after (point)))
        ((romacs-page--stop-before (point)))))

(defun romacs-page-selected-name (&optional window)
  "What names the selected item, that of WINDOW if given: (KEY ID), or nil."
  (save-excursion
    (when window (goto-char (window-point window)))
    (when-let* ((at (romacs-page-selected))) (get-text-property at 'romacs-page-item))))

(defun romacs-page--selection (focused)
  "The selected item as `romacs-list-select-setup' asks for it, a row outlined
when FOCUSED.  A chip always is, else by a quiet line: it lies on the page
itself, whose colour its fill has in a light theme."
  (when-let* ((at (romacs-page-selected)))
    (let ((row (eq (get-text-property at 'romacs-page-stop) 'row)) (end (romacs-page--end at)))
      ;; What parts a chip from the next is no part of it.
      (list at (if (get-text-property (1- end) 'romacs-page-stop) end (previous-single-property-change end 'romacs-page-stop))
            (funcall (if row #'romacs-ui-inner-row #'romacs-ui-item-chip)
                     (get-text-property at 'romacs-page-item)
                     (if focused (romacs-ui-selected-face) 'romacs-ui-surface-selected-unfocused) (or focused (not row)))))))

;;;; Moving

(defvar-local romacs-page--goal nil
  "The column that motion up and down keeps to, and where it led: (X . POINT).")

(defun romacs-page--column ()
  "The column of its window that motion up and down goes by, a float."
  (if (eq (cdr romacs-page--goal) (point)) (car romacs-page--goal)
    (if-let* ((x (car (posn-x-y (posn-at-point))))) (/ (float x) (frame-char-width)) 0.0)))

(defun romacs-page--on-row (from)
  "The item to stop at on the row of the display point is in, the one at point
or the nearest before or after it, or nil.  FROM is none."
  (let* ((beg (save-excursion (vertical-motion 0) (point)))
         (end (save-excursion (if (= (vertical-motion 1) 1) (point) (point-max))))
         (at (if (get-text-property (point) 'romacs-page-stop) (romacs-page--start (point))
               (let ((before (romacs-page--stop-before (point))) (after (romacs-page--stop-after (point))))
                 (cond ((and before (>= before beg)) before) ((and after (< after end)) after))))))
    (and at (/= at from) at)))

(defun romacs-page--step (step column)
  "Move to the next row that has an item to stop at, STEP being 1, or to the
one before, -1, near COLUMN.  Return whether there was one."
  (let ((from (romacs-page-selected)) (found nil))
    (when (and from (if (> step 0) (romacs-page--stop-after (romacs-page--end from)) (romacs-page--stop-before from)))
      (save-excursion
        (goto-char from)
        (while (and (not found) (= (vertical-motion (cons column step)) step))
          (setq found (romacs-page--on-row from))))
      (when found (goto-char found)))))

(defun romacs-page-down (n)
  "Move N rows of items down, as the window has them.
From the last one show what is under it."
  (interactive "p" romacs-page-mode)
  (let ((column (romacs-page--column)) (step (if (< n 0) -1 1)))
    (dotimes (_ (abs n))
      (unless (romacs-page--step step column)
        (cond ((< step 0) (set-window-start nil (point-min) t))
              ((not (pos-visible-in-window-p (point-max))) (scroll-up 1)))))
    (setq romacs-page--goal (cons column (point)))))

(defun romacs-page-up (n)
  "Move N rows of items up, as the window has them.
From the first one show the start of the page."
  (interactive "p" romacs-page-mode)
  (romacs-page-down (- n)))

(defun romacs-page-right (n)
  "Move N items on, no further than the last."
  (interactive "p" romacs-page-mode)
  (when-let* ((at (romacs-page-selected)))
    (dotimes (_ (abs n))
      (setq at (or (if (> n 0) (romacs-page--stop-after (romacs-page--end at)) (romacs-page--stop-before at)) at)))
    (goto-char at)))

(defun romacs-page-left (n)
  "Move N items back, no further than the first."
  (interactive "p" romacs-page-mode)
  (romacs-page-right (- n)))

(defun romacs-page-next ()
  "Move to the next item, from the last to the first."
  (interactive nil romacs-page-mode)
  (when-let* ((at (romacs-page-selected)))
    (goto-char (or (romacs-page--stop-after (romacs-page--end at)) (romacs-page--stop-after (point-min))))))

(defun romacs-page-previous ()
  "Move to the item before, from the first to the last."
  (interactive nil romacs-page-mode)
  (when-let* ((at (romacs-page-selected)))
    (goto-char (or (romacs-page--stop-before at) (romacs-page--stop-before (point-max))))))

(defun romacs-page-first ()
  "Move to the first item and show the start of the page."
  (interactive nil romacs-page-mode)
  (goto-char (or (romacs-page--stop-after (point-min)) (point-min)))
  (set-window-start nil (point-min) t))

(defun romacs-page-last ()
  "Move to the last item."
  (interactive nil romacs-page-mode)
  (goto-char (or (romacs-page--stop-before (point-max)) (point-max))))

;;;; Opening, and what Lisp asks

(defvar-local romacs-page-open-function #'ignore
  "Called with the action of an item to open it, in the page's buffer.")

(defun romacs-page-open (&optional key id)
  "Open the selected item, or the one of the section KEY that ID names."
  (interactive nil romacs-page-mode)
  (let ((at (if key (romacs-page--find (list key id)) (romacs-page-selected))))
    (if-let* ((action (and at (get-text-property at 'romacs-page-action))))
        (funcall romacs-page-open-function action)
      (user-error "Nothing to open here"))))

(defun romacs-page-open-clicked (event)
  "Open what EVENT, a click, is on.  A field takes no selection."
  (interactive "e" romacs-page-mode)
  (let ((start (event-start event)))
    (select-window (posn-window start))
    (when-let* ((at (posn-point start)) (action (get-text-property at 'romacs-page-action)))
      (when (get-text-property at 'romacs-page-stop) (goto-char (romacs-page--start at)))
      (funcall romacs-page-open-function action))))

(defun romacs-page--part (at part)
  "What the item AT has as its PART, `text' or `note', plain, or nil."
  (when-let* ((beg (text-property-any at (romacs-page--end at) 'romacs-page-part part)))
    (subst-char-in-string ?\N{NO-BREAK SPACE} ?\s
                          (buffer-substring-no-properties beg (next-single-property-change beg 'romacs-page-part nil (romacs-page--end at))))))

(defun romacs-page-items ()
  "The items of the page in order, each (KEY ID TEXT NOTE)."
  (let ((at (point-min)) (items nil))
    (while (< at (point-max))
      (pcase (get-text-property at 'romacs-page-item)
        (`(,key ,id) (push (list key id (romacs-page--part at 'text) (romacs-page--part at 'note)) items)))
      (setq at (romacs-page--end at)))
    (nreverse items)))

(defun romacs-page-goto (key id)
  "Move to the item of the section KEY that ID names, and return where it is,
or nil when there is none.  The window that shows the page moves too."
  (when-let* ((at (romacs-page--find (list key id))))
    (goto-char at)
    (when-let* ((window (get-buffer-window nil t))) (set-window-point window at))
    (romacs-list-highlight)
    at))

(defun romacs-page-places ()
  "Where point and each window that shows the page are: ((WINDOW . PLACE) ...),
point's own under nil."
  (cons (cons nil (romacs-page--place (point)))
        (mapcar (lambda (window) (cons window (romacs-page--place (window-point window)))) (get-buffer-window-list nil nil t))))

(defun romacs-page-goto-from (places key id)
  "Move to the item of the section KEY that ID names, for one that came late:
point, and each window, that is still where PLACES (`romacs-page-places')
has it, a window shown since where that has point.  Nil if there is none."
  (when-let* ((at (romacs-page--find (list key id))))
    (cl-flet ((waits (window now) (equal (romacs-page--place now) (alist-get window places (alist-get nil places)))))
      (dolist (window (get-buffer-window-list nil nil t))
        (when (waits window (window-point window)) (set-window-point window at)))
      (when (waits nil (point)) (goto-char at)))
    (romacs-list-highlight)
    t))

(defun romacs-page-heard (key id)
  "Show that something was heard of the work the item of KEY that ID names
tells of, if its state is `running'."
  (save-restriction
    (widen)
    (when-let* ((at (romacs-page--find (list key id)))
                (mark (text-property-not-all at (romacs-page--end at) 'romacs-film nil)))
      (romacs-working-heard mark 4))))

;;;; The mode

(defvar-keymap romacs-page-mode-map
  :doc "Keys of a page.  Its mode has those of what it shows."
  "n" #'romacs-page-down
  "p" #'romacs-page-up
  "<remap> <next-line>" #'romacs-page-down
  "<remap> <previous-line>" #'romacs-page-up
  "<remap> <forward-char>" #'romacs-page-right
  "<remap> <right-char>" #'romacs-page-right
  "<remap> <backward-char>" #'romacs-page-left
  "<remap> <left-char>" #'romacs-page-left
  "<remap> <beginning-of-buffer>" #'romacs-page-first
  "<remap> <end-of-buffer>" #'romacs-page-last
  "TAB" #'romacs-page-next
  "<backtab>" #'romacs-page-previous
  "RET" #'romacs-page-open
  "<mouse-2>" #'romacs-page-open-clicked
  "<follow-link>" 'mouse-face)

(defconst romacs-page--settings
  '((truncate-lines . nil) (truncate-partial-width-windows . nil) (word-wrap . t) (nobreak-char-display . nil)
    (line-spacing . 0.2) (cursor-type . nil) (buffer-undo-list . t))
  "How a page's buffer shows its text: (VARIABLE . VALUE).")

(define-minor-mode romacs-page-mode
  "Show a page (romacs-page.el) in this buffer and move over its items.
\\{romacs-page-mode-map}"
  :interactive nil
  (pcase-dolist (`(,variable . ,value) romacs-page--settings)
    (if romacs-page-mode (set (make-local-variable variable) value) (kill-local-variable variable)))
  (if romacs-page-mode (add-hook 'text-scale-mode-hook #'romacs-page--zoomed nil t)
    (remove-hook 'text-scale-mode-hook #'romacs-page--zoomed t))
  (romacs-page--zoomed)
  (romacs-list-select-setup (and romacs-page-mode #'romacs-page--selection)))

(provide 'romacs-page)
;;; romacs-page.el ends here
