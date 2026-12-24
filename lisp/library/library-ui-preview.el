;;; library-ui-preview.el --- An item of the Library, told on a card  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What the Library screen tells of the item selected, more than its row:
;; `library-ui-preview-lines' says it.  `library-ui-preview-card' puts it on a
;; card, text under a list with room for it.  Elsewhere `library-ui-preview-float'
;; has a layer over the window's last rows, whole ones, and the list goes on
;; above it.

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

(defun library-ui-preview--fields (item)
  "ITEM's year, type, source and tags on a line, or nil."
  (pcase-let* (((map :year :type :source :tags) item)
               (names (and type
                           (list (library-type-get type :label) (library-type-get type :plural))))
               (fields (delq nil (list (and year (number-to-string year)) (car names)
                                       ;; A source called as its type says nothing more.
                                       (and source (not (member-ignore-case source names)) source)
                                       (and tags (string-join tags ", "))))))
    (and fields (library-ui--muted (string-join fields " · ")))))

(defun library-ui-preview--place (item)
  "Where ITEM was left, in words, or nil."
  (let-alist (plist-get item :place)
    (cond ((plist-get item :done) (propertize "Finished" 'face 'romacs-ui-success))
          ((and (integerp .page) (integerp .pages)) (format "Left at p. %d of %d" .page .pages))
          (t (when-let* ((place (library-place-text item))) (concat "Left at " place))))))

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
               (room (- width 6 (string-width (concat notes cards)))))
    (and (or notes cards)
         (let ((titles (and titles (romacs-truncate (string-join titles ", ") (max 8 room)))))
           (string-join (delq nil (list notes titles cards)) "  ")))))

(defun library-ui-preview-lines (item width commands)
  "What to tell of ITEM, lines WIDTH columns wide at most: its title first and
last the keys, here, of COMMANDS, as `romacs-key-hints' has them."
  (let ((progress (library-progress item)) (icon (library-ui--icon (plist-get item :type))))
    (delq nil
          (list (romacs-ui-card-head (romacs-truncate (plist-get item :title) (max 8 (- width 3)))
                                     :look 'accent :icon (unless (string-empty-p icon) icon))
                (when-let* ((fields (library-ui-preview--fields item)))
                  (romacs-truncate fields width))
                (library-ui-preview--place item)
                (and progress (romacs-ui-progress progress width nil nil 'top))
                (library-ui-preview--links item width)
                (romacs-ui-rule :width width)
                (romacs-key-hints commands 'romacs-ui-card-note (max 20 width))))))

(defun library-ui-preview-card (lines)
  "LINES, `library-ui-preview-lines'', on a card."
  (romacs-ui-card (string-join (cdr lines) "\n") :head (car lines) :look 'accent :quiet t :inset 2
                  :id 'library-preview))

;;;; In a layer

(defvar-local library-ui-preview--layer nil
  "The buffer of the layer of this screen's preview, or nil.")

(defun library-ui-preview-hide ()
  "Hide the current screen's layer, if it has one."
  (when (buffer-live-p library-ui-preview--layer)
    (romacs-layer-hide library-ui-preview--layer)
    (kill-buffer library-ui-preview--layer))
  (setq library-ui-preview--layer nil))

(defun library-ui-preview--fill (lines)
  "Write LINES, each after a rail, in the current buffer."
  (let ((inhibit-read-only t)
        (rail (concat (romacs-ui-rail 'romacs-ui-accent)
                      (propertize " " 'display '(space :width 2)))))
    (setq-local cursor-type nil truncate-lines t mode-line-format nil header-line-format nil)
    (erase-buffer)
    (insert (mapconcat (lambda (line) (concat rail line)) lines "\n"))))

(defun library-ui-preview--room (window lines)
  "How a layer of LINES covers the last rows of WINDOW, whole ones:
\(ROWS PADDING . GAP), the rows above it, pixels inside its edges and below it."
  (let* ((row (with-selected-window window (default-line-height)))
         (text (* lines (frame-char-height (window-frame window))))
         (all (window-body-height window t))
         (rows (max 1 (/ (- all text (* 2 14)) row)))
         (rest (max 0 (- all text (* rows row)))))
    `(,rows ,(/ rest 2) . ,(% rest 2))))

(defun library-ui-preview--uncover (window rows)
  "Scroll WINDOW so that its point is on one of its first ROWS rows."
  (with-selected-window window
    (let ((below (- (count-lines (window-start) (pos-bol)) (1- rows))))
      (when (> below 0)
        (set-window-start window (save-excursion
                                   (goto-char (window-start))
                                   (forward-line below)
                                   (point)))))))

(defun library-ui-preview-float (lines window)
  "Show LINES, `library-ui-preview-lines'', in a layer at the foot of WINDOW.
It covers whole rows, and never the one at WINDOW's point."
  (unless (buffer-live-p library-ui-preview--layer)
    (setq library-ui-preview--layer (generate-new-buffer " *library-preview*")))
  (with-current-buffer library-ui-preview--layer (library-ui-preview--fill lines))
  (pcase-let ((`(,rows ,padding . ,gap) (library-ui-preview--room window (length lines))))
    (romacs-layer-show library-ui-preview--layer
                       :position `(window-bottom-center ,window 16 ,gap)
                       :columns (max 30 (- (window-body-width window) 6)) :lines (length lines)
                       :parameters (romacs-layer-glass-parameters romacs-layer-glass
                                                                  'romacs-ui-surface padding 10))
    (library-ui-preview--uncover window rows)))

(provide 'library-ui-preview)
;;; library-ui-preview.el ends here
