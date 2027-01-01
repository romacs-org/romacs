;;; romacs-click-menu.el --- A menu keymap shown where one clicks  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A click bound to a keymap shows it as a menu at the click
;; (`romacs-click-menu', which the key reader gives such a click), and
;; what is chosen there goes on as the rest of the keys.  `x-popup-menu'
;; shows its menus the same way (`romacs-click-menu-read').
;;
;; The menu is a floater that takes keys (`romacs-floater-take-keys'): the
;; arrows, n and p move, RET or a click chooses, <right> enters a submenu
;; and <left> leaves it, in the same place.  A question's answers have
;; letters too (`romacs-menu-answer').  ESC, or a click outside, only
;; closes it.

;;; Code:

(require 'cl-lib)
(require 'romacs-key-hint)
(require 'romacs-popup)
(require 'romacs-menu)
(require 'romacs-truncate)
(require 'romacs-ui)
(require 'romacs-ui-card)

(defvar romacs--kbd-macro-events)

(defgroup romacs-click-menu nil
  "Menus shown where one clicks."
  :group 'romacs-popup)

(defcustom romacs-click-menu-glyphs '((on . "✓") (submenu . "›") (back . "‹") (above . "▴") (below . "▾"))
  "The glyphs of a menu, (ROLE . STRING): `on' marks an item that is on,
`submenu' one that opens a menu, `back' the way out of that, `above' and
`below' an edge past which a menu taller than its room goes on."
  :type '(alist :key-type symbol :value-type string))

(defface romacs-click-menu-row '((t :inherit romacs-layer-selection :extend t))
  "The row the keys act on.")

(defface romacs-click-menu-disabled '((t :inherit romacs-popup-dim))
  "An item that cannot be chosen now.")

(defun romacs-click-menu--disabled-face ()
  "Quiet the key hints' colour towards the menu glass, keeping it readable."
  (when-let* ((ink (romacs-color-hex (face-foreground 'romacs-popup-also nil t)))
              (glass (romacs-color-hex (face-background 'romacs-popup nil t))))
    (romacs-faces-derive 'romacs-click-menu-disabled
                         (list :inherit 'romacs-popup-dim
                               :foreground (romacs-popup-legible (romacs-color-mix ink glass 0.25) 3.25)))))

(add-hook 'romacs-chrome-faces-functions #'romacs-click-menu--disabled-face 20)
(romacs-click-menu--disabled-face)

;;;; What a menu says: its rows

(cl-defstruct (romacs-click-menu-row (:constructor romacs-click-menu--row))
  "A row: KIND `item', `submenu', `back', `title', `note' or `rule'.  A
keymap row keeps its command or submenu in CONTENT and returns the events
in PATH.  For a list menu PATH is nil and CONTENT is the value to return.
ANSWER is the character that chooses it, or nil."
  kind label content path keys on help (enabled t) answer)

(defun romacs-click-menu--ask (form)
  "The value of FORM, a menu item's property; nil when it signals."
  (condition-case nil (eval form t) (error nil)))

(defun romacs-click-menu--typed (command)
  "The best keys for COMMAND that a keyboard types, or nil."
  (let ((keys (where-is-internal command nil t)))
    (if (or (null keys) (romacs-key-hint-typed-p keys)) keys
      (seq-find #'romacs-key-hint-typed-p (where-is-internal command)))))

(defun romacs-click-menu--keys (definition properties)
  "The keys to show for DEFINITION, an item's with PROPERTIES, or nil."
  (if-let* ((keys (romacs-click-menu--ask (plist-get properties :keys)))
            ((stringp keys)))
      (substitute-command-keys keys)
    (when-let* (((symbolp definition)) ((commandp definition)) ((not (eq definition #'ignore)))
                (keys (romacs-click-menu--typed definition)))
      (substring-no-properties (romacs-key-hint-description keys)))))

(defun romacs-click-menu--item (label definition path properties)
  "The row of LABEL for DEFINITION, reached by PATH, with PROPERTIES."
  (let ((map (and definition (keymapp definition) (indirect-function definition)))
        (state (cdr-safe (plist-get properties :button))))
    (romacs-click-menu--row
     :kind (cond (map 'submenu) (definition 'item) (t 'note))
     :label label :content (or map definition) :path path
     :keys (and (not map) (romacs-click-menu--keys definition properties))
     :on (and state (romacs-click-menu--ask state))
     :help (let ((help (romacs-click-menu--ask (plist-get properties :help)))) (and (stringp help) help))
     :enabled (and definition
                   (or (not (plist-member properties :enable))
                       (romacs-click-menu--ask (plist-get properties :enable)))
                   t))))

(defun romacs-click-menu--binding (binding path)
  "The row of BINDING, a menu keymap's entry at PATH; nil to show none."
  (pcase binding
    ((and `(menu-item ,name . ,rest)
          (let label (if (stringp name) name (romacs-click-menu--ask name)))
          (guard (stringp label)))
     (let* ((properties (cdr rest)) (filter (plist-get properties :filter))
            (definition (if filter (funcall filter (car rest)) (car rest))))
       (cond ((and (plist-member properties :visible)
                   (not (romacs-click-menu--ask (plist-get properties :visible))))
              nil)
             ((string-prefix-p "--" label) (romacs-click-menu--row :kind 'rule))
             (t (romacs-click-menu--item label definition path properties)))))
    (`(,(and label (pred stringp)) . ,definition)
     (if (string-prefix-p "--" label) (romacs-click-menu--row :kind 'rule)
       ;; (NAME HELP . DEFINITION) too.
       (let ((help (car-safe definition)))
         (romacs-click-menu--item label (if (stringp help) (cdr definition) definition) path
                                  (and (stringp help) (list :help help))))))))

(defun romacs-click-menu--tidy (rows)
  "ROWS without a rule at either end or after another."
  (let (kept)
    (dolist (row rows)
      (unless (and (eq (romacs-click-menu-row-kind row) 'rule)
                   (or (null kept) (eq (romacs-click-menu-row-kind (car kept)) 'rule)))
        (push row kept)))
    (when (and kept (eq (romacs-click-menu-row-kind (car kept)) 'rule)) (pop kept))
    (nreverse kept)))

(defun romacs-click-menu--titled (title rows)
  "ROWS below TITLE, unless that is nil, empty or asks to be hidden."
  (if (or (null title) (string-empty-p title) (get-text-property 0 'hide title)) rows
    (cons (romacs-click-menu--row :kind 'title :label title) rows)))

(defun romacs-click-menu--keymap-rows (map &optional path)
  "The rows of MAP, a menu keymap reached by PATH, below its title."
  (let (rows)
    (map-keymap (lambda (event binding)
                  (when-let* ((row (romacs-click-menu--binding binding (append path (list event)))))
                    (push row rows)))
                (keymap-canonicalize map))
    (romacs-click-menu--titled (keymap-prompt map) (romacs-click-menu--tidy (nreverse rows)))))

(defun romacs-click-menu--pane-rows (pane)
  "The rows of PANE, (TITLE ITEM...): an ITEM is (LABEL . VALUE), a string
nobody can choose, or a rule, \"--\" or nil."
  (romacs-click-menu--titled
   (car pane)
   (mapcar (lambda (item)
             (cond ((consp item)
                    (let ((key (get-text-property 0 'romacs-menu-key (car item))))
                      (romacs-click-menu--row :kind 'item :label (car item) :content (cdr item)
                                              :answer key :keys (and key (single-key-description key)))))
                   ((and item (not (string-prefix-p "--" item))) (romacs-click-menu--row :kind 'note :label item :enabled nil))
                   (t (romacs-click-menu--row :kind 'rule))))
           (cdr pane))))

(defun romacs-click-menu--rows (menu)
  "The rows of MENU, as `x-popup-menu' takes it."
  (cond ((keymapp menu) (romacs-click-menu--keymap-rows menu))
        ((keymapp (car-safe menu)) (mapcan #'romacs-click-menu--keymap-rows (copy-sequence menu)))
        ((stringp (car-safe menu))
         (let ((rows (mapcan #'romacs-click-menu--pane-rows (copy-sequence (cdr menu)))))
           ;; One pane may repeat the menu's title.
           (if (equal (car menu) (caadr menu)) rows (romacs-click-menu--titled (car menu) rows))))
        (t (signal 'wrong-type-argument (list 'keymapp menu)))))

;;;; The menu as text

(defun romacs-click-menu--tail (row)
  "ROW's keys and check mark, at its right edge."
  (propertize (string-join (delq nil (list (romacs-click-menu-row-keys row)
                                           (and (romacs-click-menu-row-on row) (alist-get 'on romacs-click-menu-glyphs)))) " ")
              'face (if (romacs-click-menu-row-enabled row) 'romacs-popup-key 'romacs-click-menu-disabled)))

(defun romacs-click-menu-row-command (row)
  "The binding at ROW's path, nil for a literal menu value."
  (and (romacs-click-menu-row-path row) (romacs-click-menu-row-content row)))

(defun romacs-click-menu--icon-entry (row)
  "Role of an anonymous submenu or action, by event, independent of its label."
  (when (memq (romacs-click-menu-row-kind row) '(item submenu))
    (unless (symbolp (romacs-click-menu-row-command row))
      (alist-get (car (last (romacs-click-menu-row-path row)))
                 '((paste-from-menu :icon paste) (select-paste :icon paste) (select-region :icon region)
                   (send :icon send) (org :icon org) (table :icon table) (headings :icon heading)
                   (show :icon view) (hide :icon hide) (text :icon text))))))

(defun romacs-click-menu--head (row)
  "ROW's margin, icon and label."
  (let ((kind (romacs-click-menu-row-kind row)) (label (romacs-click-menu-row-label row)))
    (concat " " (if (eq kind 'title) (propertize label 'face 'romacs-popup-title)
                  (let ((text (romacs-menu-row (romacs-click-menu-row-command row)
                                               (propertize label 'face (if (eq kind 'note) 'romacs-popup-also 'romacs-popup-description))
                                               (and (eq kind 'submenu) (alist-get 'submenu romacs-click-menu-glyphs))
                                               (romacs-click-menu--icon-entry row))))
                    (if (or (eq kind 'note) (romacs-click-menu-row-enabled row)) text (propertize text 'face 'romacs-click-menu-disabled)))))))

(defun romacs-click-menu--measured (row)
  "ROW with (HEAD PIXELS TAIL PIXELS) unless it is a rule."
  (if (eq (romacs-click-menu-row-kind row) 'rule) (list row)
    (let ((head (romacs-click-menu--head row)) (tail (romacs-click-menu--tail row)))
      (list row head (string-pixel-width head) tail (if (string-empty-p tail) 0 (string-pixel-width tail))))))

(defun romacs-click-menu--cut (text pixels cell)
  "TEXT, painted wider than PIXELS, cut to them with an ellipsis in its face.
CELL is a column's pixels."
  (romacs-truncate-painted (lambda (columns) (romacs-truncate-words text columns))
                           (min (/ pixels cell) (1- (string-width text))) pixels))

(defun romacs-click-menu--line (measured width cell inset)
  "MEASURED, a row's (HEAD PIXELS TAIL PIXELS), as WIDTH columns
of CELL pixels, starting INSET pixels from the window's left."
  (pcase-let* ((`(,head ,head-pixels ,tail ,tail-pixels) measured) (edge (* (1- width) cell)))
    (when (> tail-pixels edge)
      (setq tail (romacs-click-menu--cut tail edge cell) tail-pixels (string-pixel-width tail)))
    (let* ((at (- edge tail-pixels)) (room (if (zerop tail-pixels) at (- at cell)))
           (label (if (<= head-pixels room) head (romacs-click-menu--cut head room cell))))
      (concat label
              (unless (and (zerop tail-pixels) (>= head-pixels at))
                (propertize " " 'face (get-text-property 0 'face head) 'display `(space :align-to (,(+ inset at)))))
              tail))))

(defun romacs-click-menu--width (measured most cell)
  "The columns of CELL pixels the MEASURED rows take, up to MOST."
  (let ((widest 0))
    (pcase-dolist (`(,_row ,head ,head-pixels ,_tail ,tail-pixels) measured)
      (when head
        ;; A margin at its right, and three before its keys.
        (setq widest (max widest (+ head-pixels tail-pixels (* cell (if (zerop tail-pixels) 1 4)))))))
    (min most (ceiling widest cell))))

(defun romacs-click-menu--text (rows most &optional edges)
  "ROWS as the menu's text, at most MOST columns wide, and its width.
The last column, reserved for continuation, is the right margin.
With EDGES leave room either side for a two-cell scroll mark."
  (let* ((romacs-menu-icon-column
          (romacs-menu-icons
           (seq-filter (lambda (r) (memq (romacs-click-menu-row-kind r) '(item submenu))) rows)
           (lambda (r) (romacs-menu-icon (romacs-click-menu-row-command r) (romacs-click-menu--icon-entry r)))))
         (cell (frame-char-width (romacs-chrome-root-frame)))
         ;; Each row is measured once: a menu can have hundreds.
         (measured (mapcar #'romacs-click-menu--measured rows))
         ;; A mark replaces one blank but can paint two cells.
         (pad (if edges "  " ""))
         (inset (* cell (length pad)))
         (extra (* 2 (length pad)))
         (width (romacs-click-menu--width measured (- most extra) cell)))
    (cons (mapconcat
           (pcase-lambda (`(,row . ,texts))
             (let* ((body (if texts (romacs-click-menu--line texts width cell inset)
                            (concat " " (romacs-ui-rule :width (- width 2)))))
                    (line (if edges (concat pad body " ") body)))
               (concat (if (or (memq (romacs-click-menu-row-kind row) '(title rule)) (not (romacs-click-menu-row-enabled row))) line
                         (propertize line 'romacs-click-menu-row row 'mouse-face 'highlight
                                     'help-echo (romacs-click-menu-row-help row)))
                       "\n")))
           measured)
          (+ width extra))))

;;;; The menu shown

(defvar-local romacs-click-menu--place nil "Where the menu was asked for, (X . Y) in the root's pixels.")
(defvar-local romacs-click-menu--origin nil
  "The window and buffer the menu was asked for in, (WINDOW . BUFFER): what
its items ask about the buffer, they ask of that one.")
(defvar-local romacs-click-menu--above nil
  "The menus this submenu is in, innermost first: (ROWS . ROW), the row opened.")
(defvar-local romacs-click-menu--now nil "The rows shown.")
(defvar-local romacs-click-menu--choice nil "What was chosen, (CONTENT), or nil.")
(defvar-local romacs-click-menu--selection nil "The overlay on the row the keys act on.")

(defvar-keymap romacs-click-menu-mode-map
  :doc "Keys of a menu shown where one clicks."
  "n" #'romacs-click-menu-next "C-n" #'romacs-click-menu-next "<down>" #'romacs-click-menu-next
  "p" #'romacs-click-menu-previous "C-p" #'romacs-click-menu-previous "<up>" #'romacs-click-menu-previous
  "RET" #'romacs-click-menu-choose "<return>" #'romacs-click-menu-choose
  "<right>" #'romacs-click-menu-enter "<left>" #'romacs-click-menu-leave
  "C-g" #'romacs-click-menu-quit "<escape>" #'romacs-click-menu-quit "ESC" #'romacs-click-menu-quit "q" #'romacs-click-menu-quit)

(defun romacs-click-menu--map (rows)
  "The menu's keys, with those that answer ROWS."
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map romacs-click-menu-mode-map)
    (dolist (row rows map)
      (when-let* ((key (romacs-click-menu-row-answer row)))
        (define-key map (vector key) (lambda () (interactive) (romacs-click-menu--take row)))))))

(define-derived-mode romacs-click-menu-mode special-mode "Menu"
  "A menu shown where one clicks.
\\{romacs-click-menu-mode-map}"
  :interactive nil
  (setq-local cursor-type nil mode-line-format nil header-line-format nil truncate-lines t
              romacs-floater-row-function
              (lambda (at) (save-excursion (goto-char at) (and (romacs-click-menu--here) (pos-bol))))
              romacs-floater-select-function (lambda (row) (goto-char row) (romacs-click-menu--follow)))
  (add-hook 'window-scroll-functions #'romacs-click-menu--edges nil t))

(defun romacs-click-menu--here ()
  "The row at point, if it can be chosen."
  (get-text-property (pos-bol) 'romacs-click-menu-row))

(defun romacs-click-menu--follow ()
  "Put the selection on the row at point."
  (unless (overlayp romacs-click-menu--selection)
    (setq romacs-click-menu--selection (make-overlay (point) (point)))
    (overlay-put romacs-click-menu--selection 'romacs-block
                 (romacs-ui-box :id 'current :face 'romacs-click-menu-row :radius 5)))
  (if (romacs-click-menu--here)
      (move-overlay romacs-click-menu--selection (pos-bol) (1+ (pos-eol)))
    (delete-overlay romacs-click-menu--selection)))

(defun romacs-click-menu--edge (role)
  "Mark the row at point, the first or last shown: more follow, ROLE says where."
  (let ((mark (make-overlay (1- (pos-eol)) (pos-eol))))
    (overlay-put mark 'romacs-click-menu-edge t)
    (overlay-put mark 'evaporate t)
    (overlay-put mark 'display (propertize (alist-get role romacs-click-menu-glyphs "") 'face 'romacs-ui-muted))))

(defun romacs-click-menu--edges (window start)
  "Mark the edges of WINDOW, showing the menu from START, that cut it.
A `window-scroll-functions' hook."
  (save-excursion
    (remove-overlays (point-min) (point-max) 'romacs-click-menu-edge t)
    (goto-char start)
    (unless (bobp) (romacs-click-menu--edge 'above))
    ;; By height: a row can be taller than a line, never lower.
    (forward-line (1- (window-body-height window)))
    (goto-char (pos-bol))
    (while (and (> (point) start)
                (> (cdr (window-text-pixel-size window start (pos-eol))) (window-body-height window t)))
      (forward-line -1))
    ;; A single row has room for one mark.
    (unless (or (>= (1+ (pos-eol)) (point-max)) (and (= (point) start) (> start (point-min))))
      (romacs-click-menu--edge 'below))))

(defun romacs-click-menu--at (place width height)
  "Where a menu WIDTH by HEIGHT pixels goes, asked for at PLACE: below and
right of it, above it when there is no room below, whole in the frame."
  (let* ((root (romacs-chrome-root-frame))
         (right (frame-pixel-width root)) (bottom (romacs-chrome-bottom root)) (top (romacs-chrome-top root)))
    (cons (max 0 (min (car place) (- right width romacs-layer-margin)))
          (cond ((<= (+ (cdr place) height) bottom) (cdr place))
                ((>= (- (cdr place) height) top) (- (cdr place) height))
                (t (max top (- bottom height)))))))

(defun romacs-click-menu--draw (rows row room &optional edges)
  "Fill the buffer with ROWS within ROOM, allowing for scroll marks if EDGES.
ROW is selected, or the first one can choose.
Its (COLUMNS . LINES) as painted, a line more than ROOM's when it is cut."
  (let ((text (romacs-click-menu--text rows (car room) edges)) (inhibit-read-only t))
    (erase-buffer)
    (insert (car text))
    (goto-char (or (and row (text-property-any (point-min) (point-max) 'romacs-click-menu-row row)) (point-min)))
    (unless (romacs-click-menu--here) (romacs-click-menu--step 1))
    ;; Before it is measured: its face may be taller.
    (romacs-click-menu--follow)
    (cons (cdr text) (cdr (romacs-layer-text-size (current-buffer) (cdr text) (1+ (cdr room)))))))

(defun romacs-click-menu--show (rows &optional row)
  "Show ROWS in the menu's buffer, current, with ROW selected or the first
one can choose.  Its frame, or nil."
  (let* ((root (romacs-chrome-root-frame)) (room (romacs-popup-room 'palette))
         (scroll (> (length rows) (cdr room)))
         (size (romacs-click-menu--draw rows row room scroll))
         (lines (min (cdr size) (cdr room)))
         ;; A tall row can push a menu past its room too.
         (columns (car (if (and (not scroll) (< lines (cdr size))) (romacs-click-menu--draw rows row room t) size)))
         (edges (* 2 (plist-get (alist-get 'palette romacs-popup-look) :padding))))
    (setq romacs-click-menu--now rows)
    (use-local-map (romacs-click-menu--map rows))
    (when-let* ((frame (romacs-popup-show
                        'palette (current-buffer) :columns columns :lines lines :max-lines lines
                        :anchor (romacs-click-menu--at romacs-click-menu--place
                                                       (+ edges (* columns (frame-char-width root)))
                                                       (+ edges (* lines (frame-char-height root))))))
                (window (get-buffer-window (current-buffer) frame)))
      ;; It has a point of its own, from when it was made or last selected.
      (set-window-point window (point))
      ;; Its text is new, its start may not be.
      (romacs-click-menu--edges window (window-start window))
      frame)))

(defun romacs-click-menu--step (lines)
  "Go LINES, 1 or -1, to the next row one can choose, round the ends."
  (let ((from (pos-bol)) done)
    (while (not done)
      (if (if (> lines 0) (= (pos-eol) (point-max)) (= (pos-bol) (point-min)))
          (goto-char (if (> lines 0) (point-min) (point-max)))
        (forward-line lines))
      (goto-char (pos-bol))
      (setq done (or (romacs-click-menu--here) (= (point) from))))
    (romacs-click-menu--follow)))

;;;; Its keys

(defun romacs-click-menu-next ()
  "Go to the next item."
  (interactive nil romacs-click-menu-mode)
  (romacs-click-menu--step 1))

(defun romacs-click-menu-previous ()
  "Go to the previous item."
  (interactive nil romacs-click-menu-mode)
  (romacs-click-menu--step -1))

(defun romacs-click-menu-enter ()
  "Open the submenu at point, in this menu's place."
  (interactive nil romacs-click-menu-mode)
  (when-let* ((row (romacs-click-menu--here)) ((eq (romacs-click-menu-row-kind row) 'submenu))
              (back (concat (alist-get 'back romacs-click-menu-glyphs "") " " (romacs-click-menu-row-label row))))
    (if-let* ((rows (romacs-click-menu--below row romacs-click-menu--origin)))
        (progn
          (push (cons romacs-click-menu--now row) romacs-click-menu--above)
          (romacs-click-menu--show `(,(romacs-click-menu--row :kind 'back :label back)
                                     ,(romacs-click-menu--row :kind 'rule) ,@(cdr rows)))
          ;; Off the way back, which comes first.
          (romacs-click-menu--step 1))
      (romacs-click-menu-quit))))

(defun romacs-click-menu--below (row origin)
  "The rows of the submenu ROW opens, without its title, as (t ROW...); nil
when ORIGIN, what they are about, is gone or shows another buffer."
  (pcase-let ((`(,window . ,buffer) origin))
    (when (and (window-live-p window) (eq (window-buffer window) buffer))
      (with-selected-window window
        (cons t (seq-remove (lambda (row) (eq (romacs-click-menu-row-kind row) 'title))
                            (romacs-click-menu--keymap-rows (romacs-click-menu-row-content row)
                                                            (romacs-click-menu-row-path row))))))))

(defun romacs-click-menu-leave ()
  "Go back to the menu this submenu is in."
  (interactive nil romacs-click-menu-mode)
  (when-let* ((above (pop romacs-click-menu--above)))
    (romacs-click-menu--show (car above) (cdr above))))

(defun romacs-click-menu-choose ()
  "Choose the item at point, or open or leave the submenu it names."
  (interactive nil romacs-click-menu-mode)
  (when-let* ((row (romacs-click-menu--here)))
    (pcase (romacs-click-menu-row-kind row)
      ('submenu (romacs-click-menu-enter))
      ('back (romacs-click-menu-leave))
      (_ (romacs-click-menu--take row)))))

(defun romacs-click-menu--take (row)
  "Choose ROW, an item, which closes the menu."
  (setq romacs-click-menu--choice (list (or (romacs-click-menu-row-path row) (romacs-click-menu-row-content row))))
  (romacs-popup-dismiss (current-buffer)))

(defun romacs-click-menu-quit ()
  "Close the menu; nothing is chosen."
  (interactive nil romacs-click-menu-mode)
  (romacs-popup-dismiss (current-buffer)))

;;;; Asking

(defun romacs-click-menu-active-p (&optional origin)
  "Non-nil when a click menu is taking keys, for buffer ORIGIN if given."
  (when-let* ((menu (romacs-floater-keys-buffer))
              ((eq (buffer-local-value 'major-mode menu) 'romacs-click-menu-mode)))
    (or (null origin) (eq origin (cdr (buffer-local-value 'romacs-click-menu--origin menu))))))

(defun romacs-click-menu-dismiss (&optional origin)
  "Close the active click menu, only when it belongs to buffer ORIGIN if given.
Return non-nil when a menu was closed."
  (when (romacs-click-menu-active-p origin)
    (romacs-popup-dismiss (romacs-floater-keys-buffer))
    t))

(defun romacs-click-menu--pixels (position)
  "The place POSITION names, as `x-popup-menu' takes it, as (X . Y) in the
root frame's pixels: an event's, ((X Y) WINDOW) or t, the pointer's."
  (let* ((posn (and (romacs-menu--mouse-p position) (event-start position)))
         (window (cond (posn (posn-window posn)) ((consp position) (cadr position))))
         (xy (cond (posn (posn-x-y posn)) ((consp position) (cons (caar position) (cadar position)))))
         (frame (if (windowp window) (window-frame window) window))
         (at (if (and (framep frame) (car xy) (cdr xy))
                 (let ((edges (if (windowp window) (window-edges window posn nil t) '(0 0))))
                   (cons frame (cons (+ (car xy) (car edges)) (+ (cdr xy) (cadr edges)))))
               (mouse-pixel-position))))
    (or (cdr (frame-root-pixel-position at)) (cons 0 0))))

(defun romacs-click-menu-read (menu position)
  "Show MENU, as `x-popup-menu' takes it, at POSITION and wait for an answer:
\(VALUE), an item's, or nil when the menu was closed."
  (let ((rows (romacs-click-menu--rows menu)) (place (romacs-click-menu--pixels position)) (this-command this-command)
        (origin (cons (selected-window) (window-buffer))) (buffer (generate-new-buffer " *romacs-click-menu*")))
    (unwind-protect
        (progn
          ;; The release of the press that opened it is no click.
          (when (romacs-menu--mouse-p position) (romacs--pointer-spend position))
          (when (with-current-buffer buffer
                  (romacs-click-menu-mode)
                  (setq romacs-click-menu--place place romacs-click-menu--origin origin)
                  (and rows (romacs-click-menu--show rows)))
            (romacs-popup-take-keys buffer)
            (romacs-floater-read-keys buffer)
            ;; Reading changed the current buffer.
            (buffer-local-value 'romacs-click-menu--choice buffer)))
      (kill-buffer buffer))))

(defun romacs-click-menu (event)
  "Show the keymap that the click EVENT is bound to as a menu, and go on with
what is chosen there: EVENT and the item's own events are read as keys.
A keyboard macro gets those and not the way to them through the menu."
  (declare (completion ignore))
  (interactive "e")
  (let* ((map (key-binding (this-single-command-keys))) (recorded romacs--kbd-macro-events)
         (chosen (and (keymapp map) (car (romacs-click-menu-read map event)))))
    (if chosen
        (progn
          (setq prefix-arg current-prefix-arg
                unread-command-events (append (mapcar (lambda (key) (cons 'no-record key)) (cons event chosen))
                                              unread-command-events))
          (when defining-kbd-macro (setq romacs--kbd-macro-events (append (reverse chosen) recorded))))
      (cancel-kbd-macro-events)
      ;; What closed the menu goes on, unrecorded: it was, on its way in.
      (dolist (key unread-command-events)
        (when (eq (car-safe key) 'no-record) (store-kbd-macro-event (cdr key)))))))

(provide 'romacs-click-menu)
;;; romacs-click-menu.el ends here
