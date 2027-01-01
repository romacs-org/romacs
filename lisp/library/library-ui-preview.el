;;; library-ui-preview.el --- An item of the Library, told on a card  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What the Library screen tells of the item selected, more than its row:
;; `library-ui-preview-lines' says it, and `library-ui-preview-card' puts it on
;; a card, text under a list with room for it.  Elsewhere the same card is in a
;; layer over the window's last rows (`library-ui-preview-float'), whole ones as
;; they are displayed, and the list goes on above it.

;;; Code:

(require 'library)
(require 'library-ui-look)
(require 'romacs-key-hint)
(require 'romacs-layer)
(require 'romacs-truncate)

(defvar library-backlinks-functions nil
  "Functions of an item's id, the first of which to know what links to it says.
It returns a plist or nil: :nodes, the notes, :themata, the cards, and :titles,
the notes' titles.")

;;;; What is told

(defun library-ui-preview--named (names room)
  "NAMES with commas between, and how many more there are than fit in ROOM."
  (let ((text (string-join names (library-ui--muted ", "))) (count (length names)))
    (if (<= (string-width text) room) text
      (let* ((more (lambda (n) (if (> n 0) (library-ui--muted (format " +%d" n)) "")))
             (room (- room (string-width (funcall more count)))) (kept 0) (used 0))
        (cl-loop for name in names for width = (+ (string-width name) (if (= kept 0) 0 2))
                 while (<= (+ used width) room) do (cl-incf kept) (cl-incf used width))
        (if (= kept 0) (concat (romacs-truncate (car names) (max 4 room)) (funcall more (1- count)))
          (concat (string-join (take kept names) (library-ui--muted ", "))
                  (funcall more (- count kept))))))))

(defun library-ui-preview--fields (item width)
  "ITEM's year, type, source and tags on a line WIDTH columns wide, or nil."
  (pcase-let* (((map :year :type :source :tags) item)
               (names (and type
                           (list (library-type-get type :label) (library-type-get type :plural))))
               (fields (delq nil (list (and year (number-to-string year)) (car names)
                                       ;; One called as its type says nothing more.
                                       (and source (not (member-ignore-case source names))
                                            source))))
               (dot (library-ui--muted " · "))
               (told (string-join (mapcar #'library-ui--muted fields) dot))
               (told (if (and fields tags) (concat told dot) told))
               (told (romacs-truncate (romacs-mask-url-passwords told) width)))
    (and (or fields tags)
         (concat told (and tags (library-ui-preview--named
                                 (library-ui--short-first tags)
                                 (max 4 (- width (string-width told)))))))))

(defun library-ui-preview--place (item)
  "Where ITEM was left, in words, or nil."
  (let-alist (plist-get item :place)
    (cond ((plist-get item :done) (propertize "Finished" 'face 'romacs-ui-success))
          ((and (integerp .page) (integerp .pages)) (format "Left at p. %d of %d" .page .pages))
          ((and-let* (((library-part-finished-p item)) (part (library-part-text item)))
             (concat (propertize "Finished" 'face 'romacs-ui-success) " " part)))
          (t (when-let* ((place (library-ui--place-text item))) (concat "Left at " place))))))

(defun library-ui-preview--unplaced (item)
  "What to say of ITEM when it was left nowhere."
  (if-let* ((ago (library-ui--ago (plist-get item :opened)))) (concat "Opened " ago)
    (library-ui--muted "Not started")))

(defun library-ui-preview--count (role things name)
  "THINGS, each a NAME, counted in a box after ROLE's icon; nil for none."
  (and things
       (romacs-ui-tag (string-trim (format "%s %d %s%s" (library-ui--icon role 'library-ui-muted)
                                           (length things) name (if (cdr things) "s" "")))
                      :face 'library-ui-tag-surface :bleed '(0 . -3))))

(defun library-ui-preview--links (item width)
  "What links to ITEM on a line WIDTH columns wide, or nil."
  (pcase-let* (((map :nodes :themata :titles)
                (run-hook-with-args-until-success 'library-backlinks-functions
                                                  (plist-get item :id)))
               (notes (library-ui-preview--count 'scratch nodes "note"))
               (cards (library-ui-preview--count 'study themata "card"))
               (room (- width 6 (string-width (concat notes cards))))
               (from (and titles (> room 24) (library-ui--muted "linked from"))))
    (and (or notes cards)
         (let ((titles (and titles (library-ui-preview--named titles (max 8 (- room (if from 13 0)))))))
           (string-join (delq nil (list cards notes from titles)) "  ")))))

(defconst library-ui-preview-whole 7 "The lines a card tells of an item on, when WHOLE.")

(defun library-ui-preview--title (title icon width whole)
  "Head lines for TITLE with ICON in WIDTH columns.  A fixed WHOLE card has one."
  (let* ((title (romacs-mask-url-passwords title))
         (room (max 8 (- width 3)))
         (cut (and (not whole) (romacs--string-cut title room)))
         (split (and cut (string-match-p " [^ ]*\\'" (substring title 0 (1+ cut))))))
    (list (romacs-ui-card-head (if split (substring title 0 split) (romacs-truncate title room))
                               :look 'accent :icon (unless (string-empty-p icon) (concat icon " ")))
          (and split (romacs-ui-card-head (romacs-truncate (substring title (1+ split)) room)
                                         :look 'accent :icon (unless (string-empty-p icon) "  "))))))

(defun library-ui-preview-lines (item width commands &optional whole)
  "What to tell of ITEM, lines WIDTH columns wide at most: its title first and
last the keys of COMMANDS, if any, as `romacs-key-hints' has them.  WHOLE is
to say as well what there is not, so that every item takes as many lines."
  (let* ((progress (if (and whole (plist-get item :done)) 1.0 (library-ui--progress item)))
         (place (or (library-ui-preview--place item)
                    (and whole (library-ui-preview--unplaced item))))
         (fields (or (library-ui-preview--fields item width)
                     (and whole (library-ui--muted "No type, year or tags"))))
         (links (or (library-ui-preview--links item width)
                    (and whole (library-ui--muted "No notes or cards"))))
         (icon (library-ui--icon (plist-get item :type))))
    (delq nil
          (append (library-ui-preview--title (plist-get item :title) icon width whole)
                  (list fields
                        (and place (romacs-truncate place width))
                        (and progress (romacs-ui-progress progress (library-ui-drawn-width width)))
                        links
                        ;; A bar of nothing read would be one more rule: its room is here.
                        (and whole (not progress) "")
                        ;; The bar parts the keys from the rest as well.
                        (and commands (or links (not progress)) (romacs-ui-rule :width (library-ui-drawn-width width)))
                        (and commands (romacs-key-hints commands 'romacs-ui-card-note (max 20 width))))))))

(defconst library-ui-preview--ends 12 "The pixels over the text of the card, and under it.")

(defun library-ui-preview-card (lines)
  "LINES, `library-ui-preview-lines'', on a card."
  (let* ((l (romacs-ui-space 'l))
         (inside (max 2 (- (* 3 (default-font-width)) l))))
    (romacs-ui-block
     (romacs-ui-block (concat (string-join lines "\n") "\n") :id 'library-preview :face 'romacs-ui-surface
                      :edge t :rail 'romacs-ui-accent :radius 8 :pad (cons inside library-ui-preview--ends))
     :id 'library-preview-margin :pad (cons l 0))))

;;;; In a layer

(defvar-local library-ui-preview--layer nil
  "The buffer of the layer of this screen's preview, or nil.")

(defun library-ui-preview-hide ()
  "Hide the current screen's layer, if it has one."
  (when (buffer-live-p library-ui-preview--layer)
    (romacs-layer-hide library-ui-preview--layer)
    (kill-buffer library-ui-preview--layer))
  (setq library-ui-preview--layer nil))

(defconst library-ui-preview--gap 20 "The pixels under the card in its layer.")

(defconst library-ui-preview--air (+ library-ui-preview--gap (* 2 library-ui-preview--ends))
  "The pixels of the card's layer that no line has: the gap under the card,
and the room in it.")

(defconst library-ui-preview--edge 1 "The pixel left at the foot, of the window's own frame.")

(defvar-local library-ui-preview--lines 0 "How many lines the card in this layer has.")
(defvar-local library-ui-preview--put-at nil "Where this layer was put last.")

(defun library-ui-preview-over ()
  "The window this screen's layer was put over last, or nil."
  (and (buffer-live-p library-ui-preview--layer) (car (buffer-local-value 'library-ui-preview--put-at library-ui-preview--layer))))

(defun library-ui-preview--row (window y)
  "The row WINDOW displays at the pixel Y of its text, or nil: (POSITION . TOP)."
  (when-let* ((over (- (nth 1 (window-inside-pixel-edges window))
                       (nth 1 (window-pixel-edges window))))
              ;; It counts from above the header.
              (posn (posn-at-x-y 0 (+ y over) window)) (at (posn-point posn))
              (at (with-current-buffer (window-buffer window)
                    (save-excursion (goto-char at) (pos-bol))))
              (top (posn-at-point at window)))
    (cons at (cdr (posn-x-y top)))))

(defun library-ui-preview--top (window lines)
  "The pixel of WINDOW's text that a layer of a card of LINES starts at."
  (- (window-body-height window t) library-ui-preview--air
     ;; A line over the card, for the box's edge and a gap.
     (* (1+ lines) (window-default-line-height window))))

(defun library-ui-preview-fits-p (window)
  "Whether the layer leaves WINDOW a whole row, the one at point, to show."
  (>= (library-ui-preview--top window library-ui-preview-whole)
      (window-default-line-height window)))

(defun library-ui-preview--room (window lines)
  "The first row the layer of a card of LINES covers in WINDOW.
It is as `library-ui-preview--row' has it, the lowest that leaves the card
its place."
  (let* ((y (max 0 (library-ui-preview--top window lines)))
         (row (library-ui-preview--row window y)))
    ;; Where the text has ended there is no row to keep whole.
    (if (and row (< (car row) (with-current-buffer (window-buffer window) (point-max))))
        ;; The room over a row is not the row: a card may cover that.
        ;; A tag's outline starts a pixel over the row, in the room under the last.
        (cons (car row) (max 0 (min y (- (cdr row) 4))))
      (cons (if row (car row) (window-end window)) y))))

(defun library-ui-preview--uncover (window from)
  "Have the row at WINDOW's point be above the one at FROM, the first covered.
A command that scrolls takes point along, and any other the window.  Return
whether something had to move."
  (with-selected-window window
    (cond ((< (point) (window-start)) (set-window-start window (pos-bol)) t)
          ((>= (point) from)
           (let ((lines (1+ (count-lines from (pos-bol)))))
             (if (and (symbolp this-command) (get this-command 'scroll-command))
                 (forward-line (- lines))
               ;; The row at point is one to show.
               (set-window-start window (min (pos-bol)
                                             (save-excursion (goto-char (window-start))
                                                             (forward-line lines)
                                                             (point))))))
           t))))

(defun library-ui-preview-keep-clear (window)
  "Have this screen's layer, if it has one, cover no part of the row at
WINDOW's point and of no other row a part, as they are displayed now."
  (when-let* ((layer library-ui-preview--layer) ((buffer-live-p layer))
              ((library-ui-preview-fits-p window))
              (lines (buffer-local-value 'library-ui-preview--lines layer))
              (room (library-ui-preview--room window lines)))
    (when (library-ui-preview--uncover window (car room))
      (setq room (library-ui-preview--room window lines)))
    (library-ui-preview--put window lines (cdr room))))

(defun library-ui-preview--breathe ()
  "Have the room the card in the current buffer leaves in its place over it,
but for the gap under it.  No line is lower than one of text."
  (pcase-let* ((`(,height ,line) (last library-ui-preview--put-at 2)) (inhibit-read-only t)
               (slack (- height (* library-ui-preview--lines line) library-ui-preview--air))
               ;; In lines without the spacing, which comes after this one too.
               (over (- (* (1+ library-ui--spacing) (/ slack (float line))) library-ui--spacing)))
    (put-text-property (point-min) (1+ (point-min)) 'display
                       `(space :width (1) :height ,(max 1.0 over) :ascent 58))))

(defun library-ui-preview--put (window lines top)
  "Put the layer, of a card of LINES, over WINDOW from TOP to its foot."
  (pcase-let* ((`(,left ,edge . ,_) (window-edges window t nil t))
               (width (window-body-width window t))
               (height (- (window-body-height window t) top library-ui-preview--edge))
               (place (list window left edge top width height (window-default-line-height window))))
    (unless (equal place (buffer-local-value 'library-ui-preview--put-at library-ui-preview--layer))
      (with-current-buffer library-ui-preview--layer
        (setq library-ui-preview--put-at place)
        (library-ui-preview--breathe))
      (let ((frame (romacs-layer-show library-ui-preview--layer
                                      :position `(pixel ,left ,(+ edge top))
                                      :root (window-frame window)
                                      :columns (window-body-width window) :lines (1+ lines)
                                      :parameters `((child-frame-border-width . 0)
                                                    (romacs-layer-anchor . ,window)))))
        (set-frame-size frame width height t)))))

(defun library-ui-preview-float (lines window item)
  "Show ITEM's LINES in a layer at the foot of WINDOW,
on the card and in the place there that they have under a few rows."
  (unless (buffer-live-p library-ui-preview--layer)
    (setq library-ui-preview--layer (generate-new-buffer " *library-preview*")))
  (let ((zoom (romacs-ui-zoom)))
    ;; Its lines are as high as the screen's.
    (with-current-buffer library-ui-preview--layer
      (setq-local line-spacing library-ui--spacing
                  library-selected-item-function (lambda () item))
      (unless (= zoom (romacs-ui-zoom)) (text-scale-set zoom))))
  (with-current-buffer library-ui-preview--layer
    (let ((inhibit-read-only t))
      (setq-local cursor-type nil truncate-lines t mode-line-format nil header-line-format nil)
      (erase-buffer)
      (insert " \n" (library-ui-preview-card lines)))
    ;; A card as high as the last is where that was put after this command.
    (if (and library-ui-preview--put-at (= library-ui-preview--lines (length lines)))
        (library-ui-preview--breathe)
      (setq library-ui-preview--lines (length lines) library-ui-preview--put-at nil)))
  (unless (buffer-local-value 'library-ui-preview--put-at library-ui-preview--layer)
    (library-ui-preview-keep-clear window)))

(provide 'library-ui-preview)
;;; library-ui-preview.el ends here
