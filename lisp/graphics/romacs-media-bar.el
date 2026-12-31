;;; romacs-media-bar.el --- A transient timeline over playing media  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep the controls in a non-focusing layer.  Neither the video surface
;; nor an inline link changes size or text when the controls appear.
;; The source buffer owns the layer.  Only the player receives seeks.

;;; Code:

(require 'cl-lib)
(require 'romacs-layer)
(require 'romacs-surface)
(require 'romacs-ui)
(require 'romacs-media-preview)

(declare-function romacs-media--go "romacs-media" (seconds how))

(defcustom romacs-media-bar-visibility 'auto
  "When to show the timeline of audio and video, including inline videos."
  :type '(choice (const auto) (const always) (const hidden))
  :group 'romacs-media)

(defcustom romacs-media-bar-delay 3
  "Seconds to show the automatic timeline at the start and after activity."
  :type 'number :group 'romacs-media)

(defcustom romacs-media-bar-pause-delay 1.5
  "Seconds to show the automatic timeline on pause.
Zero suppresses the pause notification.  Moving over the timeline
keeps it visible until the pointer leaves."
  :type 'number :group 'romacs-media)

(defface romacs-media-bar-played '((t :inherit romacs-ui-rule-accent))
  "Played portion and handle of the timeline."
  :group 'romacs-media)

(cl-defstruct (romacs-media-bar (:conc-name romacs-media-bar--))
  "Playback status, player ownership and the source buffer's transient layer."
  owner overlay status timer layer placement press pointer hover until)

(defvar-local romacs-media-bar--current nil)

(defun romacs-media--clock (seconds)
  (if seconds
      (let ((n (truncate seconds)))
        (if (< n 3600) (format "%d:%02d" (/ n 60) (% n 60))
          (format "%d:%02d:%02d" (/ n 3600) (/ (% n 3600) 60) (% n 60))))
    "--:--"))

(defun romacs-media-bar--duration (status)
  (when-let* ((duration (alist-get 'duration status)))
    (and (> duration 0) duration)))

(defun romacs-media-bar--label (status width hover)
  (let* ((time (alist-get 'time status))
         (duration (romacs-media-bar--duration status))
         (left (and time duration (max 0 (- (truncate duration) (truncate time)))))
         (volume (alist-get 'volume status))
         (speed (alist-get 'speed status))
         (state (if (alist-get 'pause status) "Paused" "Playing"))
         (label (if (and hover duration)
                    (concat "Seek " (romacs-media--clock (* duration hover)))
                  (romacs-media--clock time))))
    (let ((full (concat label " / " (romacs-media--clock duration))))
      (when (and left (<= (+ (length full) 4 (length (romacs-media--clock left))) width))
        (setq label full)))
    (dolist (part (list (and left (> left 0)
                             (let ((clock (romacs-media--clock left)))
                               (concat (if (< width (+ (length label) 4 (length clock)))
                                           " −" "   −") clock)))
                        (and speed (format "   %.2fx" speed))
                        (and volume (format "   Vol %.0f%%" volume))))
      (when (and part (<= (+ (string-width label) (string-width part)) width))
        (setq label (concat label part))))
    (if (<= (+ (length state) 2 (string-width label)) width)
        (concat (propertize state 'face 'romacs-media-bar-played) "  " label)
      label)))

(defun romacs-media-bar--text (status width hover)
  (let* ((duration (romacs-media-bar--duration status))
         (time (alist-get 'time status))
         (fraction (and time duration (max 0 (min 1 (/ (float time) duration)))))
         (played (and fraction (round (* (1- width) fraction)))))
    (concat (romacs-media-bar--label status width hover) "\n"
            (if played
                (concat (when (> played 0)
                          (romacs-ui-rule :style 'accent :width played :face 'romacs-media-bar-played))
                        (propertize "●" 'face 'romacs-media-bar-played)
                        (when (< (1+ played) width)
                          (romacs-ui-rule :width (- width played 1))))
              (romacs-ui-rule :style 'dashed :width width)))))

(defun romacs-media-bar--bounds (window overlay)
  "Return the visible video rectangle in WINDOW, clipping inline OVERLAY."
  (let ((edges (romacs-chrome-window-edges window)))
    (if (not overlay) edges
      (when-let* ((pos (overlay-start overlay))
                  (at (posn-at-point pos window))
                  (xy (posn-x-y at))
                  (spec (cdr-safe (overlay-get overlay 'display)))
                  (width (plist-get spec :width))
                  (height (plist-get spec :height)))
        (pcase-let* ((`(,l ,top ,r ,bottom) edges)
                     (x (+ l (car xy))) (y (+ top (cdr xy))))
          (list (max l x) (max top y) (min r (+ x width)) (min bottom (+ y height))))))))

(defun romacs-media-bar--inside (pointer bounds)
  (and pointer (<= (nth 0 bounds) (car pointer)) (< (car pointer) (nth 2 bounds))
       (<= (nth 1 bounds) (cdr pointer)) (< (cdr pointer) (nth 3 bounds))))

(defun romacs-media-bar--placement-for (window bounds)
  "Return (ROOT X Y COLUMNS CELL HEIGHT PADDING) within BOUNDS."
  (pcase-let* ((`(,l ,top ,r ,bottom) bounds)
               (root (window-frame window))
               (cell (frame-char-width root))
               (height (* 2 (frame-char-height root)))
               (pad (if romacs-layer-glass 8 1))
               (cols (min 76 (/ (- r l (* 2 pad) 16) cell))))
    (when (and (>= cols 13) (>= (- bottom top) (+ height (* 2 pad) 12)))
      (list root (+ l (/ (- r l (* cols cell)) 2) (- pad))
            (- bottom height (* 2 pad) 10) cols cell height pad))))

(defun romacs-media-bar--fraction (placement x)
  "Map root pixel X to the nearest point of PLACEMENT's track."
  (let ((cell (nth 4 placement)))
    (min 1.0 (max 0.0 (/ (- x (nth 1 placement) (nth 6 placement) (* 0.5 cell))
                         (* (float cell) (- (nth 3 placement) 2)))))))

(defun romacs-media-bar--over (placement pointer)
  (pcase-let ((`(,_ ,x ,y ,cols ,cell ,height ,pad) placement))
    (when (romacs-media-bar--inside pointer (list x y (+ x (* cols cell) pad pad) (+ y height pad pad)))
      (romacs-media-bar--fraction placement (car pointer)))))

(defun romacs-media-bar--point (posn)
  (when-let* ((window (posn-window posn))
              ((window-live-p window))
              (xy (posn-x-y posn))
              (edges (window-edges window (null (posn-area posn)) nil t)))
    (cons (+ (car edges) (car xy)) (+ (cadr edges) (cdr xy)))))

(defun romacs-media-bar-press (event)
  "Remember the visible track at the start of pointer EVENT."
  (interactive "e")
  (when-let* ((start (event-start event))
              (window (posn-window start))
              ((window-live-p window)))
    (with-current-buffer (window-buffer window)
      (let* ((bar romacs-media-bar--current)
             (place (and bar (romacs-media-bar--placement bar))))
        (when bar (setf (romacs-media-bar--press bar) place))
        (cond
         ((derived-mode-p 'romacs-surface-view-mode)
          (romacs-surface-view-select-window event))
         ((not (and place (romacs-media-bar--over place (romacs-media-bar--point start))))
          (mouse-set-point event)))))))

(put 'romacs-media-bar-press 'completion-predicate #'ignore)

(defun romacs-media-bar-seek (event)
  "Seek on a timeline click or drag EVENT, once on release."
  (interactive "e")
  (when-let* ((start (event-start event))
              (window (posn-window start))
              ((window-live-p window)))
    (with-current-buffer (window-buffer window)
      (when-let* ((bar romacs-media-bar--current)
                  (place (prog1 (romacs-media-bar--press bar)
                           (setf (romacs-media-bar--press bar) nil)))
                  ((eq (window-frame window) (car place)))
                  ((romacs-media-bar--over place (romacs-media-bar--point start)))
                  (end (romacs-media-bar--point (event-end event)))
                  (duration (romacs-media-bar--duration (romacs-media-bar--status bar)))
                  (owner (romacs-media-bar--owner bar))
                  ((buffer-live-p owner)))
        (romacs-media-bar-reveal)
        (let ((seconds (* duration (romacs-media-bar--fraction place (car end)))))
          (with-current-buffer owner
            (romacs-media--go seconds "absolute")))))))

(put 'romacs-media-bar-seek 'completion-predicate #'ignore)

(defvar-keymap romacs-media-bar-map
  :doc "Pointer controls for a video surface with a timeline."
  "<down-mouse-1>" #'romacs-media-bar-press
  "<mouse-1>" #'romacs-media-bar-seek
  "<drag-mouse-1>" #'romacs-media-bar-seek)

(defun romacs-media-bar--make-layer ()
  (with-current-buffer (generate-new-buffer " *video timeline*")
    (buffer-disable-undo)
    (setq-local mode-line-format nil header-line-format nil cursor-type nil
                truncate-lines t buffer-read-only t)
    (current-buffer)))

(defun romacs-media-bar--draw (bar place hover)
  (pcase-let* ((`(,root ,x ,y ,columns ,_ ,_ ,pad) place)
               (layer (or (and (buffer-live-p (romacs-media-bar--layer bar))
                               (romacs-media-bar--layer bar))
                          (setf (romacs-media-bar--layer bar)
                                (romacs-media-bar--make-layer))))
               (text (romacs-media-bar--text (romacs-media-bar--status bar) (1- columns) hover)))
    (with-current-buffer layer
      (unless (equal-including-properties (buffer-string) text)
        (let ((inhibit-read-only t))
          (with-silent-modifications
            (erase-buffer)
            (insert text)
            (goto-char (point-min))))))
    (unless (equal place (romacs-media-bar--placement bar))
      (romacs-layer-show layer :root root :position (list 'pixel x y)
                         :columns columns :lines 2
                         :parameters (cons '(romacs-layer-pointer-passthrough . t)
                                           (romacs-layer-glass-parameters romacs-layer-glass nil pad)))
      (setf (romacs-media-bar--placement bar) place))))

(defun romacs-media-bar--hide (bar)
  (when (romacs-media-bar--placement bar)
    (setf (romacs-media-bar--placement bar) nil
          (romacs-media-bar--hover bar) nil)
    (when (buffer-live-p (romacs-media-bar--layer bar))
      (romacs-layer-hide (romacs-media-bar--layer bar)))))

(defun romacs-media-bar-reveal (&optional pause)
  "Show the automatic timeline briefly, using the shorter delay on PAUSE."
  (when-let* ((bar romacs-media-bar--current))
    (let ((delay (if pause
                     romacs-media-bar-pause-delay romacs-media-bar-delay)))
      (setf (romacs-media-bar--until bar) (+ (float-time) (max 0 delay))))))

(defun romacs-media-bar--update (bar bounds place pointer)
  (let* ((moved (not (equal pointer (romacs-media-bar--pointer bar))))
         (over (romacs-media-bar--over place pointer))
         (hover (and (or moved (romacs-media-bar--hover bar)) over)))
    (when (or (and moved (romacs-media-bar--inside pointer bounds))
              (and (romacs-media-bar--hover bar) (not over)))
      (romacs-media-bar-reveal))
    (setf (romacs-media-bar--pointer bar) pointer
          (romacs-media-bar--hover bar) hover)
    (if (or (eq romacs-media-bar-visibility 'always)
            (and (eq romacs-media-bar-visibility 'auto)
                 (or hover (< (float-time) (romacs-media-bar--until bar)))))
        (romacs-media-bar--draw bar place hover)
      (romacs-media-bar--hide bar))))

(defun romacs-media-bar--tick (source bar)
  (when (buffer-live-p source)
    (with-current-buffer source
      (when (eq bar romacs-media-bar--current)
        (let* ((at (frame-root-pixel-position (mouse-pixel-position)))
               (pointer (cdr at)))
          (when (or (romacs-media-bar--placement bar)
                    (eq romacs-media-bar-visibility 'always)
                    (and (eq romacs-media-bar-visibility 'auto)
                         (or (< (float-time) (romacs-media-bar--until bar))
                             (not (equal pointer (romacs-media-bar--pointer bar))))))
            (romacs-media-bar--refresh bar (or (car at) (romacs-chrome-root-frame)) pointer))
          (setf (romacs-media-bar--pointer bar) pointer))))))

(defun romacs-media-bar--refresh (bar root pointer)
  (if-let* (((not (eq romacs-media-bar-visibility 'hidden)))
            (windows (get-buffer-window-list (current-buffer) nil 'visible))
            (window (or (and pointer (seq-find
                                     (lambda (w)
                                       (and (eq root (window-frame w))
                                            (romacs-media-bar--inside pointer (window-edges w t nil t))))
                                     windows))
                        (get-buffer-window (current-buffer) root)
                        (car windows)))
            (bounds (romacs-media-bar--bounds window (romacs-media-bar--overlay bar)))
            (place (romacs-media-bar--placement-for window bounds)))
      (romacs-media-bar--update bar bounds place (and (eq root (window-frame window)) pointer))
    (romacs-media-bar--hide bar)))

(defun romacs-media-bar-close ()
  "Release this source's timer and layer."
  (when-let* ((bar romacs-media-bar--current))
    (setq romacs-media-bar--current nil)
    (remove-hook 'kill-buffer-hook #'romacs-media-bar-close t)
    (remove-hook 'change-major-mode-hook #'romacs-media-bar-close t)
    (when-let* ((timer (romacs-media-bar--timer bar))) (cancel-timer timer))
    (when (buffer-live-p (romacs-media-bar--layer bar))
      (kill-buffer (romacs-media-bar--layer bar)))))

(defun romacs-media-bar--ending-p (status)
  "Whether STATUS is paused within the last report interval of the movie."
  ;; The player parks on the final frame, slightly before the duration.
  (when-let* (((alist-get 'pause status))
              (duration (romacs-media-bar--duration status))
              (time (alist-get 'time status)))
    (<= (- duration time) 0.25)))

(defun romacs-media-bar-status (status &optional overlay)
  "Track playback STATUS in this buffer, optionally at inline OVERLAY."
  (when (and (display-graphic-p) (not noninteractive))
    (unless romacs-media-bar--current
      (let ((bar (make-romacs-media-bar
                  :owner (if overlay (overlay-get overlay 'romacs-media-owner) (current-buffer))
                  :overlay overlay :until 0
                  :pointer (cdr (frame-root-pixel-position (mouse-pixel-position))))))
        (setq romacs-media-bar--current bar)
        (add-hook 'kill-buffer-hook #'romacs-media-bar-close nil t)
        (add-hook 'change-major-mode-hook #'romacs-media-bar-close nil t)
        (setf (romacs-media-bar--timer bar)
              (run-at-time 0 0.1 #'romacs-media-bar--tick (current-buffer) bar))))
    (let* ((bar romacs-media-bar--current)
           (old (romacs-media-bar--status bar)))
      (setf (romacs-media-bar--status bar) status)
      (when (or (and old (not (eq (alist-get 'pause status) (alist-get 'pause old)))
                     (not (and overlay (romacs-media-bar--ending-p status))))
                (and (not overlay)
                     (or (not old)
                         (and (not (romacs-media-bar--duration old))
                              (romacs-media-bar--duration status)))))
        (setf (romacs-media-bar--hover bar) nil)
        (romacs-media-bar-reveal (alist-get 'pause status))))))

(provide 'romacs-media-bar)
;;; romacs-media-bar.el ends here
