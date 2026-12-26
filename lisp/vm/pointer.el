;;; pointer.el --- The mouse events of the pointer  -*- lexical-binding: t -*-
(progn

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Evaluated once per VM, with its prelude (prims/mod.rs `PRELUDES'), or
;; with the command loop's Lisp half (prims/keyboard.rs `LISP_HALF') in a
;; VM that skipped it.

;;; Code:

;; keyboard.c make_lispy_event's buttons and wheel: the host reads
;; (romacs-pointer PREFIX BASE X Y AMOUNT AGE PANEL REPLACED PIXELS) from
;; the pointer (command.rs `PointerEvent'), and these make it GNU's event.

(defun internal--track-mouse (bodyfun)
  "Call BODYFUN with mouse movement events enabled."
  (let ((track-mouse t))
    (funcall bodyfun)))

(defvar romacs--pointer-last nil
  "The last button press or wheel turn, for counting clicks: (BASE FRAME X
Y TIME COUNT), keyboard.c's button_down_time and double_click_count.")
(defvar romacs--pointer-pressed nil
  "Each button now down, (BASE POSITION X Y COUNT PANEL [TAKEN]): its base
name, where it was pressed (keyboard.c's button_down_location), its click
count, the floating panel it was pressed on, or nil, and whether someone
there took the press.")
(defvar romacs--pointer-spent nil
  "The base name of each button now down whose press was used up.")

(defun romacs--pointer-count (base frame x y time)
  "The click count of BASE at X, Y of FRAME at TIME, in milliseconds: one
more than the last such press's while it came within `double-click-time'
of it and within `double-click-fuzz' pixels, else 1; now the last."
  (let* ((last romacs--pointer-last)
         (fuzz double-click-fuzz)
         (count (if (and last
                         (eq (nth 0 last) base) (eq (nth 1 last) frame)
                         (<= (abs (- x (nth 2 last))) fuzz) (<= (abs (- y (nth 3 last))) fuzz)
                         (or (eq double-click-time t)
                             (and (integerp double-click-time) (< (- time (nth 4 last)) double-click-time))))
                    (1+ (nth 5 last))
                  1)))
    (setq romacs--pointer-last (list base frame x y time count))
    count))

(defun romacs--pointer-frame ()
  "The top-level frame of the selected one: where the host's X and Y are."
  (let ((frame (selected-frame)))
    (while (frame-parent frame) (setq frame (frame-parent frame)))
    frame))

(defun romacs--pointer-spend (event)
  "Use up the press EVENT: its release is no event, and it counts towards
no double click.  A newer press of its button stands."
  (let* ((position (event-start event))
         (press (assoc (symbol-name (event-basic-type event)) romacs--pointer-pressed)))
    (when (equal (nth 1 press) position)
      (setq romacs--pointer-pressed (delq press romacs--pointer-pressed)
            romacs--pointer-spent (cons (car press) romacs--pointer-spent))
      (when (eql (nth 4 romacs--pointer-last) (nth 3 position)) (setq romacs--pointer-last nil)))))

;;;; A click on a panel's row

;; A press on a row and its release are two events, and between them the
;; row can go: a key moves the selection, a timer draws other rows.  So
;; the press is kept here, by who reads the events, and any event but its
;; own release ends it (read_char.rs `end_gesture').

(defvar romacs--gesture nil
  "The click under way on a panel's row, or nil: (RELEASE BUFFER ROW . SHOWN),
the event that completes it, the panel's buffer, the row and what the
panel showed at the press.")

(defun romacs-gesture-hold (event row shown)
  "Note that EVENT pressed a button on ROW of a panel that shows SHOWN: a
list of what stands for its rows, `eql' as long as they stay.  Pressed
while another button is down, it is no click."
  (let* ((name (symbol-name (car event))) (at (string-search "down-" name)))
    (setq romacs--gesture
          (unless (or romacs--pointer-spent (cdr romacs--pointer-pressed))
            (cons (intern (concat (substring name 0 at) (substring name (+ at 5))))
                  (cons (window-buffer (posn-window (event-start event))) (cons row shown)))))))

(defun romacs-gesture-shows-p (shown)
  "Whether a button is down on a row of a panel that showed SHOWN then and
does now: its rows are to stay under the pointer."
  (let ((then (nthcdr 3 romacs--gesture)))
    (and then (= (length then) (length shown))
         (progn (while (and then (eql (car then) (car shown))) (setq then (cdr then) shown (cdr shown)))
                (null then)))))

(defun romacs-gesture-choose-p (event row selected shown)
  "Whether EVENT, on ROW, completes the click under way, which it ends.
SELECTED is the panel's selected row and SHOWN what it shows
\(`romacs-gesture-hold'): a click chooses the row it pressed, while that
is the selected one and no other rows came."
  (prog1 (and row (eq (car event) (car romacs--gesture))
              (equal row (nth 2 romacs--gesture)) (equal row selected)
              (romacs-gesture-shows-p shown))
    (setq romacs--gesture nil)))

(defun romacs-gesture-end (buffer)
  "End the click under way on BUFFER's panel, if any: it chooses nothing."
  (when (eq buffer (nth 1 romacs--gesture)) (setq romacs--gesture nil)))

;;;; Whose event it is

(defun romacs--pointer-keyless-p (panel)
  "Whether no click gives the floating PANEL, or nil, the keys: a menu, a
card or a message, not a prompt or an input."
  (and panel (frame-parameter panel 'no-accept-focus)))

(defun romacs--pointer-reads-as (panel event held)
  "The name EVENT on the floating PANEL is read by, or nil when it is for
nobody there.  It is for a menu taking keys, for what reads the drag of
HELD, its button's press, or for the panel's own map or one of its text
at the place, by the name they bind.  The global map's commands are for
the windows.  A child frame that is no panel of Romacs's and takes keys
is a window as any other."
  (let ((layer (frame-parameter panel 'romacs-layer-interaction)) (window (car (nth 1 event))))
    (cond ((not (or layer (romacs--pointer-keyless-p panel))) (car event))
          ((and (windowp window)
                (with-current-buffer (window-buffer window) (romacs--pointer-bound-name event))))
          ((eq layer 'transient) (car event))
          ((and track-mouse (nth 6 held)) (romacs--pointer-drag-name event window)))))

(defun romacs--pointer-drag-name (event window)
  "The name of EVENT, in WINDOW or nil, by which it moves or ends a drag
under way on a panel.  Modifiers held by its end are not the drag's, and
no command of the global map ends one."
  (let ((plain (intern (replace-regexp-in-string "\\`\\(?:[ACHMSs]-\\)+" "" (symbol-name (car event))))))
    (cond ((or (eq plain 'mouse-movement) (not romacs--reading-command-keys)) (car event))
          ((and (windowp window)
                (with-current-buffer (window-buffer window)
                  (romacs--pointer-bound-name (cons (romacs--pointer-name nil 1 (symbol-name plain)) (cdr event))))))
          (t 'mouse-cancel))))

(defun romacs--pointer-bound-name (event)
  "The name of EVENT that the current buffer's own maps bind at its place,
or nil: as the key reader looks for it, a third click is a second one, and
that a click, unless they tell them apart."
  (let* ((name (car event)) (text (symbol-name name)) (position (nth 1 event))
         (area (and (symbolp (nth 1 position)) (nth 1 position)))
         (names (list text (string-replace "triple-" "double-" text)
                      (replace-regexp-in-string "\\(?:double\\|triple\\)-" "" text)))
         bound)
    (while (and names (not bound))
      (when (romacs--pointer-bound-p (intern (car names)) position area)
        (setq bound (intern (car names)))
        (put bound 'event-kind (get name 'event-kind)))
      (setq names (cdr names)))
    bound))

(defun romacs--pointer-bound-p (name position area)
  "Whether the current buffer's own maps bind the event NAME at POSITION,
in AREA of its window or, when nil, its text: the buffer's map, or the
text's there or in the string shown there."
  (let* ((window (car position)) (string (nth 4 position))
         (at (or (nth 5 position) (and (integerp (nth 1 position)) (nth 1 position))))
         (maps (list (current-local-map))))
    (dolist (property '(keymap local-map))
      (when at (push (get-char-property at property window) maps))
      (when (consp string) (push (get-text-property (cdr string) property (car string)) maps)))
    (let ((keys (if area (vector area name) (vector name))) bound)
    (while (and maps (not bound))
      (let ((binding (and (car maps) (lookup-key (car maps) keys))))
        (setq bound (and binding (not (integerp binding))) maps (cdr maps))))
      bound)))

(defun romacs--pointer-name (prefix count base)
  "The event symbol of BASE, clicked COUNT times, after modifiers PREFIX."
  (let ((name (intern (concat (and prefix (symbol-name prefix))
                              (cond ((= count 2) "double-") ((> count 2) "triple-"))
                              base))))
    (put name 'event-kind 'mouse-click)
    name))

(defun romacs--band-string-at (position)
  "The (STRING . INDEX) of POSITION, a place in a window's pane header,
mode line or header line, as its `posn-string': the line's text and the
character under X, the position's X, or nil past it.  A pane header is
the window's tab line; Rust keeps its text as painted
\(`romacs--pane-header-string-at')."
  (if (eq (nth 1 position) 'tab-line)
      (romacs--pane-header-string-at (nth 0 position) (car (nth 2 position)))
    (romacs--line-string-at position)))

(defun romacs--line-string-at (position)
  "The (STRING . INDEX) of POSITION in a window's mode line or header
line (`romacs--band-string-at')."
  (let* ((window (nth 0 position)) (x (car (nth 2 position)))
         (format (window-parameter window (if (eq (nth 1 position) 'mode-line) 'mode-line-format 'header-line-format)))
         (string (format-mode-line (or format (buffer-local-value (if (eq (nth 1 position) 'mode-line) 'mode-line-format 'header-line-format)
                                                                   (window-buffer window)))
                                   t window))
         (low 0) (high (length string)))
    ;; The largest index whose text before it is no wider than X.
    (while (> (- high low) 1)
      (let ((middle (/ (+ low high) 2)))
        (if (<= (string-pixel-width (substring string 0 middle) (window-buffer window)) x) (setq low middle) (setq high middle))))
    (and (< 0 (length string)) (<= x (string-pixel-width string (window-buffer window))) (cons string low))))

(defun romacs--pointer-event (pointer)
  "The mouse event of host event POINTER, (romacs-pointer PREFIX BASE X Y
AMOUNT AGE PANEL REPLACED PIXELS), as (NAME POSITION [COUNT [LINES
\[(0 . PIXELS)]]]).
Outside a window a matching release ends what tracks the button: a
synchronous mouse read by a drag, a command's transient map by
`mouse-cancel', which runs no drag command.
A release where its press was is a click.  A wheel counts its turns
in the same time as clicks.  A finger's pixels go to a command that takes
them \(`romacs--pointer-takes-pixels-p'), its whole lines to any other and
to a panel.
X and Y are PANEL's when it is on a floating panel.  To a button pressed
on a panel all else is outside, and a panel is to one pressed elsewhere.
An event nobody on PANEL takes (`romacs--pointer-reads-as') is none, nor is
a press on rows that were REPLACED before it was read.  Any but a motion
ends the click under way (`romacs--gesture')."
  ;; Pressed again or released, it is no more what was used up.
  (setq romacs--pointer-spent (delete (string-remove-prefix "down-" (symbol-name (nth 2 pointer))) romacs--pointer-spent))
  (let* ((panel (nth 7 pointer)) (text (symbol-name (nth 2 pointer)))
         (held (if (equal text "mouse-movement") (car romacs--pointer-pressed)
                 (assoc text romacs--pointer-pressed)))
         (event (cond ((and (nth 5 held) (not (frame-live-p (nth 5 held))))
                       (setq romacs--pointer-pressed (delq held romacs--pointer-pressed))
                       nil)
                      ((and (nth 8 pointer) (romacs--pointer-keyless-p panel)) nil)
                      ((or (null held) (eq panel (nth 5 held))) (romacs--pointer-event-on panel pointer))
                      ((equal text "mouse-movement") nil)
                      ;; Its place on another frame says nothing here.
                      (t (setq panel (nth 5 held))
                         (romacs--pointer-event-on panel (list 'romacs-pointer (nth 1 pointer) (nth 2 pointer) -1 -1
                                                               (nth 5 pointer) (nth 6 pointer)))))))
    (when (and panel (consp event))
      (let ((name (romacs--pointer-reads-as panel event held)))
        (setq event (and name (cons name (cdr event))))
        (when (and name (string-prefix-p "down-" text)) (nconc (car romacs--pointer-pressed) (list t)))))
    (unless (or event (equal text "mouse-movement")) (setq romacs--gesture nil))
    event))

(defun romacs--pointer-event-on (panel pointer)
  "The mouse event of POINTER on PANEL, or on the windows when nil
\(`romacs--pointer-event')."
  (let* ((prefix (nth 1 pointer)) (base (nth 2 pointer))
         (x (nth 3 pointer)) (y (nth 4 pointer)) (amount (nth 5 pointer))
         (time (- (truncate (* 1000 (float-time))) (or (nth 6 pointer) 0)))
         (text (symbol-name base)) (frame (or panel (romacs--pointer-frame)))
         (press (cdr (assoc text romacs--pointer-pressed)))
         (position (progn
                     ;; A release ends its press, wherever it comes.
                     (when press (setq romacs--pointer-pressed (assoc-delete-all text romacs--pointer-pressed)))
                     (posn-at-x-y (max -1 x) (max -1 y) frame))))
    (when (or (nth 1 position)
              (and press track-mouse (or (not romacs--reading-command-keys) (not (eq track-mouse t)))))
      (setcar (nthcdr 3 position) time)
      ;; A wheel over a band has no use for its string.
      (when (and (memq (nth 1 position) '(tab-line mode-line header-line)) (not (string-prefix-p "wheel-" text)))
        (setcar (nthcdr 4 position) (condition-case nil (romacs--band-string-at position) (error nil))))
      (cond
       ((eq base 'mouse-movement)
        (and track-mouse (list base position)))
       ((string-prefix-p "down-" text)
        ;; Where no click takes the keys each is its own: a menu's rows,
        ;; pressed one after another, are no double click.
        (let ((count (if (romacs--pointer-keyless-p panel) 1 (romacs--pointer-count base frame x y time)))
              (button (substring text 5)))
          (setq romacs--pointer-pressed (cons (list button position x y count panel) (assoc-delete-all button romacs--pointer-pressed)))
          (if (= count 1)
              (list (romacs--pointer-name prefix 1 text) position)
            (list (romacs--pointer-name prefix count text) position count))))
       ((string-prefix-p "wheel-" text)
        (let ((pixels (or (nth 9 pointer) 0)))
          (cond
           ((and (not prefix) (not panel) (/= pixels 0) (romacs--pointer-takes-pixels-p base position))
            (list (romacs--pointer-name nil 1 text) position 1 amount (cons 0 pixels)))
           ((> amount 0)
            (let ((count (romacs--pointer-count base frame x y time)))
              (append (list (romacs--pointer-name prefix count text) position)
                      (and (or (> count 1) (> amount 1)) (list count))
                      (and (> amount 1) (list amount))))))))
       (press (romacs--pointer-release prefix text press position x y amount))))))

(defun romacs--pointer-takes-pixels-p (base position)
  "Non-nil if a wheel event BASE at POSITION runs a command that scrolls
by pixels: one whose `romacs-takes-pixels' property is a function that
says so, called in the buffer under the pointer."
  (and romacs--reading-command-keys
       ;; Past a prefix a sequence takes whole turns.
       (equal (this-single-command-keys) [])
       (let* ((event (list (romacs--pointer-name nil 1 (symbol-name base)) position))
              (area (nth 1 position))
              (command (key-binding (if (symbolp area) (vector area event) (vector event))))
              (takes (and (symbolp command) (get command 'romacs-takes-pixels)))
              (window (nth 0 position)))
         (and takes (windowp window)
              (with-current-buffer (window-buffer window) (funcall takes))))))

(defun romacs--pointer-release (prefix text press position x y travel)
  "Finish PRESS of button TEXT at POSITION (X, Y), with modifiers PREFIX.
TRAVEL is how far from the press the pointer went meanwhile: on a panel
that takes no keys, there and back is a drag and no click on its rows."
  (let ((count (nth 3 press)))
    (cond
     ;; A plain `read-key' tracker can replay a drag as a command, and a
     ;; command's transient map (`mouse-drag-track') leaves the release to
     ;; one.  Cancel outside every window: both end, and no command gets a
     ;; place that is none.  Raw readers such as widgets need the posn.
     ((and (null (nth 1 position))
           (or romacs--reading-command-keys
               (and (eq track-mouse t) (boundp 'read-key-empty-map) (eq overriding-local-map read-key-empty-map))))
      'mouse-cancel)
     ((or (null (nth 1 position))
          (>= (abs (- x (nth 1 press))) double-click-fuzz)
          (>= (abs (- y (nth 2 press))) double-click-fuzz)
          (and (>= travel double-click-fuzz) (romacs--pointer-keyless-p (nth 4 press))))
      (list (romacs--pointer-name prefix count (concat "drag-" text)) (car press) position count))
     (t (append (list (romacs--pointer-name prefix count text) position)
                (and (> count 1) (list count)))))))

)
