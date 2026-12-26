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
(require 'romacs-popup)
(require 'romacs-menu)
(require 'romacs-ui)

(defvar romacs--kbd-macro-events)

(defgroup romacs-click-menu nil
  "Menus shown where one clicks."
  :group 'romacs-popup)

(defcustom romacs-click-menu-glyphs '((on . "✓") (submenu . "›") (back . "‹"))
  "The glyphs of a menu, (ROLE . STRING): `on' marks an item that is on,
`submenu' one that opens a menu, `back' the way out of that."
  :type '(alist :key-type symbol :value-type string))

(defface romacs-click-menu-row '((t :inherit romacs-complete-current))
  "The row the keys act on.")

(defface romacs-click-menu-disabled '((t :inherit romacs-popup-dim))
  "An item that cannot be chosen now.")

;;;; What a menu says: its rows

(cl-defstruct (romacs-click-menu-row (:constructor romacs-click-menu--row))
  "A row: KIND `item', `submenu', `back', `title' or `rule'.  An item's CONTENT is
its value, a submenu's its keymap; its PATH, the events that lead to it.
ANSWER is the character that chooses it, or nil."
  kind label content path keys on help (enabled t) answer)

(defun romacs-click-menu--ask (form)
  "The value of FORM, a menu item's property; nil when it signals."
  (condition-case nil (eval form t) (error nil)))

(defun romacs-click-menu--keys (definition properties)
  "The keys to show for DEFINITION, an item's with PROPERTIES, or nil."
  (if-let* ((keys (romacs-click-menu--ask (plist-get properties :keys)))
            ((stringp keys)))
      (substitute-command-keys keys)
    (when-let* (((symbolp definition)) ((commandp definition)) ((not (eq definition #'ignore)))
                (keys (where-is-internal definition nil t))
                ((not (or (mouse-event-p (aref keys 0)) (memq (aref keys 0) '(menu-bar tool-bar tab-bar))))))
      (substring-no-properties (key-description keys)))))

(defun romacs-click-menu--item (label definition path properties)
  "The row of LABEL for DEFINITION, reached by PATH, with PROPERTIES."
  (let ((map (and definition (keymapp definition) (indirect-function definition)))
        (state (cdr-safe (plist-get properties :button))))
    (romacs-click-menu--row
     :kind (if map 'submenu 'item) :label label :content (or map path) :path path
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
                   ((and item (not (string-prefix-p "--" item))) (romacs-click-menu--row :kind 'item :label item :enabled nil))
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

(defun romacs-click-menu--mark (row marks)
  "What stands before ROW's label: its state where MARKS, some row having one."
  (let ((on (alist-get 'on romacs-click-menu-glyphs "")))
    (cond ((not marks) "")
          ((romacs-click-menu-row-on row) (concat on " "))
          (t (make-string (1+ (string-width on)) ?\s)))))

(defun romacs-click-menu--tail (row)
  "What stands at ROW's right: its keys, or the sign of a submenu."
  (pcase (romacs-click-menu-row-kind row)
    ('submenu (propertize (alist-get 'submenu romacs-click-menu-glyphs "") 'face 'romacs-popup-dim))
    (_ (propertize (or (romacs-click-menu-row-keys row) "")
                   'face (if (romacs-click-menu-row-enabled row) 'romacs-popup-also 'romacs-click-menu-disabled)))))

(defun romacs-click-menu--line (row marks width)
  "ROW as a line WIDTH columns wide: where MARKS, with room for its state."
  (let* ((head (concat " " (romacs-click-menu--mark row marks) (romacs-click-menu-row-label row)))
         (tail (romacs-click-menu--tail row))
         (line (truncate-string-to-width head (- width (string-width tail) 2) nil ?\s "…")))
    (concat (propertize line 'face (if (romacs-click-menu-row-enabled row) 'romacs-popup-description
                                     'romacs-click-menu-disabled))
            " " tail " ")))

(defun romacs-click-menu--width (rows marks most)
  "The columns ROWS take, with MARKS as `romacs-click-menu--line', up to MOST."
  (let ((widest 0))
    (dolist (row rows (min most widest))
      (unless (eq (romacs-click-menu-row-kind row) 'rule)
        (let ((tail (string-width (romacs-click-menu--tail row))))
          (setq widest (max widest (+ (string-width (romacs-click-menu--mark row marks))
                                      (string-width (romacs-click-menu-row-label row))
                                      ;; A margin each side, and three before its keys.
                                      (if (zerop tail) 3 (+ tail 5))))))))))

(defun romacs-click-menu--text (rows most)
  "ROWS as the menu's text, at most MOST columns wide, and its width."
  (let* ((marks (seq-some #'romacs-click-menu-row-on rows))
         (width (romacs-click-menu--width rows marks most)))
    (cons (mapconcat
           (lambda (row)
             (pcase (romacs-click-menu-row-kind row)
               ('rule (concat " " (romacs-ui-rule :width (- width 2))))
               ('title (propertize (concat " " (truncate-string-to-width (romacs-click-menu-row-label row) (- width 2) nil nil "…"))
                                   'face 'romacs-popup-title))
               (_ (let ((line (romacs-click-menu--line row marks width)))
                    (if (not (romacs-click-menu-row-enabled row)) line
                      (propertize line 'romacs-click-menu-row row 'mouse-face 'highlight
                                  'help-echo (romacs-click-menu-row-help row)))))))
           rows "\n")
          width)))

;;;; The menu shown

(defvar-local romacs-click-menu--place nil "Where the menu was asked for, (X . Y) in the root's pixels.")
(defvar-local romacs-click-menu--origin nil
  "The window and buffer the menu was asked for in, (WINDOW . BUFFER): what
its items ask about the buffer, they ask of that one.")
(defvar-local romacs-click-menu--above nil "The menus this submenu is in, innermost first: (ROWS . POINT).")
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
              romacs-floater-select-function (lambda (row) (goto-char row) (romacs-click-menu--follow))))

(defun romacs-click-menu--here ()
  "The row at point, if it can be chosen."
  (get-text-property (pos-bol) 'romacs-click-menu-row))

(defun romacs-click-menu--follow ()
  "Put the selection on the row at point."
  (unless (overlayp romacs-click-menu--selection)
    (setq romacs-click-menu--selection (make-overlay (point) (point)))
    (overlay-put romacs-click-menu--selection 'face 'romacs-click-menu-row))
  (if (romacs-click-menu--here)
      (move-overlay romacs-click-menu--selection (pos-bol) (min (point-max) (1+ (pos-eol))))
    (delete-overlay romacs-click-menu--selection)))

(defun romacs-click-menu--at (place width height)
  "Where a menu WIDTH by HEIGHT pixels goes, asked for at PLACE: below and
right of it, above it when there is no room below, whole in the frame."
  (let* ((root (romacs-chrome-root-frame))
         (right (frame-pixel-width root)) (bottom (romacs-chrome-bottom root)) (top (romacs-chrome-top root)))
    (cons (max 0 (min (car place) (- right width romacs-layer-margin)))
          (cond ((<= (+ (cdr place) height) bottom) (cdr place))
                ((>= (- (cdr place) height) top) (- (cdr place) height))
                (t (max top (- bottom height)))))))

(defun romacs-click-menu--show (rows &optional point)
  "Show ROWS in the menu's buffer, current, with point at POINT or on the
first row one can choose.  Its frame, or nil."
  (let* ((root (romacs-chrome-root-frame)) (room (romacs-popup-room 'palette))
         (text (romacs-click-menu--text rows (1- (car room))))
         ;; A row's last column would be the continuation glyph's.
         (columns (1+ (cdr text)))
         (lines (min (length rows) (cdr room)))
         (edges (* 2 (plist-get (alist-get 'palette romacs-popup-look) :padding)))
         (inhibit-read-only t))
    (setq romacs-click-menu--now rows)
    (use-local-map (romacs-click-menu--map rows))
    (erase-buffer)
    (insert (car text))
    (goto-char (or point (point-min)))
    (unless (romacs-click-menu--here) (romacs-click-menu--step 1))
    (romacs-click-menu--follow)
    (romacs-popup-show 'palette (current-buffer) :columns columns :lines lines :max-lines lines
                       :anchor (romacs-click-menu--at romacs-click-menu--place
                                                      (+ edges (* columns (frame-char-width root)))
                                                      (+ edges (* lines (frame-char-height root)))))))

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
          (push (cons romacs-click-menu--now (point)) romacs-click-menu--above)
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
  (setq romacs-click-menu--choice (list (romacs-click-menu-row-content row)))
  (romacs-popup-dismiss (current-buffer)))

(defun romacs-click-menu-quit ()
  "Close the menu; nothing is chosen."
  (interactive nil romacs-click-menu-mode)
  (romacs-popup-dismiss (current-buffer)))

;;;; Asking

(defun romacs-click-menu--pixels (position)
  "The place POSITION names, as `x-popup-menu' takes it, as (X . Y) in the
root frame's pixels: an event's, ((X Y) WINDOW) or t, the pointer's."
  (let* ((posn (and (romacs-menu--mouse-p position) (event-start position)))
         (window (cond (posn (posn-window posn)) ((consp position) (cadr position))))
         (xy (cond (posn (posn-x-y posn)) ((consp position) (cons (caar position) (cadar position)))))
         (frame (if (windowp window) (window-frame window) window)))
    (if (not (and xy (or (framep frame) (setq frame nil))))
        (let ((pointer (cdr (mouse-pixel-position))))
          (if (car pointer) pointer (cons 0 0)))
      (let ((edges (if (windowp window) (window-edges window posn nil t) '(0 0)))
            (at (if (frame-parent frame) (frame-position frame) '(0 . 0))))
        (cons (+ (car xy) (car edges) (car at)) (+ (cdr xy) (cadr edges) (cdr at)))))))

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
