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
;; (romacs-pointer PREFIX BASE X Y LINES AGE) from the pointer
;; (command.rs `PointerEvent'), and these make it GNU's event.

(defun internal--track-mouse (bodyfun)
  "Call BODYFUN with mouse movement events enabled."
  (let ((track-mouse t))
    (funcall bodyfun)))

(defvar romacs--pointer-last nil
  "The last button press or wheel turn, for counting clicks: (BASE FRAME X
Y TIME COUNT), keyboard.c's button_down_time and double_click_count.")
(defvar romacs--pointer-pressed nil
  "Each button now down, (BASE POSITION X Y COUNT PANEL): its base name,
where it was pressed (keyboard.c's button_down_location), its click count
and the floating panel it was pressed on, or nil.")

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
  "Use up the button EVENT pressed: its release is no event."
  (let ((name (symbol-name (event-basic-type event))))
    (setq romacs--pointer-pressed (assoc-delete-all name romacs--pointer-pressed))))

(defun romacs--pointer-keyless-p (panel)
  "Whether no click gives the floating PANEL, or nil, the keys: a menu, a
card or a message, not a prompt or an input."
  (and panel (frame-parameter panel 'no-accept-focus)))

(defun romacs--pointer-taken-p (panel event)
  "Whether EVENT on the floating PANEL is for someone there: a panel that
takes keys, or whose own map, or text at the place, binds the event.  The
global map's commands are for the windows: on another panel a click is
nobody's."
  (or (not (romacs--pointer-keyless-p panel))
      (eq (frame-parameter panel 'romacs-layer-interaction) 'transient)
      (let* ((position (nth 1 event)) (window (car position)) (area (nth 1 position))
             (at (or (nth 5 position) (and (integerp area) area)))
             (keys (if (and area (symbolp area)) (vector area (car event)) (vector (car event)))))
        (and (windowp window)
             (with-current-buffer (window-buffer window)
               (or (romacs--pointer-binds-p (and at (get-char-property at 'keymap window)) keys)
                   (romacs--pointer-binds-p (and at (get-char-property at 'local-map window)) keys)
                   (romacs--pointer-binds-p (current-local-map) keys)))))))

(defun romacs--pointer-binds-p (map keys)
  "Whether MAP, or nil, binds KEYS."
  (let ((binding (and map (lookup-key map keys))))
    (and binding (not (integerp binding)))))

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
LINES AGE PANEL), as (NAME POSITION [COUNT [LINES]]).
Outside a window a matching release ends what tracks the button: a
synchronous mouse read by a drag, a command's transient map by
`mouse-cancel', which runs no drag command.
A release where its press was is a click.  A wheel counts its turns
in the same time as clicks.
X and Y are PANEL's when it is on a floating panel.  To a button pressed
on a panel all else is outside, and a panel is to one pressed elsewhere.
An event nobody on PANEL takes (`romacs--pointer-taken-p') is none."
  (let* ((panel (nth 7 pointer)) (text (symbol-name (nth 2 pointer)))
         (held (if (equal text "mouse-movement") (car romacs--pointer-pressed)
                 (assoc text romacs--pointer-pressed)))
         (event (cond ((and (nth 5 held) (not (frame-live-p (nth 5 held))))
                       (setq romacs--pointer-pressed (delq held romacs--pointer-pressed))
                       nil)
                      ((or (null held) (eq panel (nth 5 held))) (romacs--pointer-event-on panel pointer))
                      ((equal text "mouse-movement") nil)
                      ;; Its place on another frame says nothing here.
                      (t (setq panel (nth 5 held))
                         (romacs--pointer-event-on panel (list 'romacs-pointer (nth 1 pointer) (nth 2 pointer) -1 -1
                                                               (nth 5 pointer) (nth 6 pointer)))))))
    (and event (or (null panel) (not (consp event)) (romacs--pointer-taken-p panel event)) event)))

(defun romacs--pointer-event-on (panel pointer)
  "The mouse event of POINTER on PANEL, or on the windows when nil
\(`romacs--pointer-event')."
  (let* ((prefix (nth 1 pointer)) (base (nth 2 pointer))
         (x (nth 3 pointer)) (y (nth 4 pointer)) (lines (nth 5 pointer))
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
        (let ((count (romacs--pointer-count base frame x y time)))
          (append (list (romacs--pointer-name prefix count text) position)
                  (and (or (> count 1) (> lines 1)) (list count))
                  (and (> lines 1) (list lines)))))
       (press (romacs--pointer-release prefix text press position x y))))))

(defun romacs--pointer-release (prefix text press position x y)
  "Finish PRESS of button TEXT at POSITION (X, Y), with modifiers PREFIX."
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
          (>= (abs (- y (nth 2 press))) double-click-fuzz))
      (list (romacs--pointer-name prefix count (concat "drag-" text)) (car press) position count))
     (t (append (list (romacs--pointer-name prefix count text) position)
                (and (> count 1) (list count)))))))

)
