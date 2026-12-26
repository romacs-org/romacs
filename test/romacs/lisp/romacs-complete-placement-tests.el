;;; romacs-complete-placement-tests.el --- Where the panel goes -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-complete)

(defconst romacs-complete-placement-tests--ch 20 "Line height.")
(defconst romacs-complete-placement-tests--mini 20 "Minibuffer window height.")
(defconst romacs-complete-placement-tests--border 8 "Layer border.")
(defconst romacs-complete-placement-tests--mode-line 900 "Mode line's top.")

(defun romacs-complete-placement-tests--place (position rows)
  "The panel's (TOP . BOTTOM) outer edges at POSITION with ROWS candidates,
on a 1600x1000 frame with 20-pixel lines and its mode line at 900."
  (let ((romacs-complete-position position)
        (romacs-complete-count 12)
        (romacs-complete--prompt-width nil)
        (border romacs-complete-placement-tests--border))
    (cl-letf (((symbol-function 'frame-parent) (lambda (&rest _) 'root))
              ((symbol-function 'frame-parameter)
               (lambda (_ name) (and (eq name 'child-frame-border-width) border)))
              ((symbol-function 'frame-char-height) (lambda (&rest _) romacs-complete-placement-tests--ch))
              ((symbol-function 'frame-char-width) (lambda (&rest _) 10))
              ((symbol-function 'minibuffer-window) (lambda (&rest _) 'mini))
              ((symbol-function 'window-pixel-height)
               (lambda (&rest _) romacs-complete-placement-tests--mini))
              ((symbol-function 'frame-text-width) (lambda (&rest _) 1600))
              ((symbol-function 'frame-native-width) (lambda (&rest _) 1600))
              ((symbol-function 'frame-text-height) (lambda (&rest _) 1000))
              ((symbol-function 'frame-internal-border-width) (lambda (&rest _) 0))
              ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 0))
              ((symbol-function 'romacs-complete--mode-line-top)
               (lambda (&rest _) romacs-complete-placement-tests--mode-line))
              ((symbol-function 'romacs-complete--rows) (lambda () romacs-complete-count)))
      (pcase-let ((`(,_ ,top ,_ ,height) (romacs-complete--placement 'panel rows)))
        (cons top (+ top height (* 2 border)))))))

(ert-deftest romacs-complete-bottom-panel-sits-on-the-mode-line ()
  "At `bottom' a prompt-only panel is one line tall and ends a line above
the mode line, as one with four candidates does: the panel grows upward."
  (let ((none (romacs-complete-placement-tests--place 'bottom 0))
        (four (romacs-complete-placement-tests--place 'bottom 4))
        (edge (- romacs-complete-placement-tests--mode-line romacs-complete-placement-tests--ch)))
    (should (= (cdr none) edge))
    (should (= (cdr four) edge))
    (should (= (- (cdr none) (car none))
               (+ romacs-complete-placement-tests--mini (* 2 romacs-complete-placement-tests--border))))
    (should (= (- (car none) (car four)) (* 4 romacs-complete-placement-tests--ch)))))

(ert-deftest romacs-complete-top-and-center-panels-keep-their-input-still ()
  "At `top' and `center' the input stays where the tallest panel starts,
whatever the number of candidates."
  (dolist (position '(top center))
    (let ((none (romacs-complete-placement-tests--place position 0))
          (four (romacs-complete-placement-tests--place position 4)))
      (should (= (car none) (car four)))
      (should (= (- (cdr four) (cdr none)) (* 4 romacs-complete-placement-tests--ch)))))
  (should (= (car (romacs-complete-placement-tests--place 'center 0))
             (/ (- 1000 (+ (* 12 romacs-complete-placement-tests--ch) romacs-complete-placement-tests--mini
                           (* 2 romacs-complete-placement-tests--border)))
                2))))

(ert-deftest romacs-complete-bottom-prompt-refits-on-parent-resize ()
  "Resizing the parent frame refits an active `bottom' prompt without file preview."
  (with-temp-buffer
    (insert "Answer: ")
    (let* ((romacs-complete-mode t)
           (romacs-complete-position 'bottom)
           (romacs-complete--layer 'panel)
           (romacs-complete--prompt-width 80)
           (romacs-complete--prompt-lines 1)
           (romacs-complete--prompt-height 20)
           (mode-line 900)
           (frame-width 1600)
           (frame-height 1000)
           (placed nil))
      (cl-letf (((symbol-function 'frame-live-p) (lambda (f) (eq f 'panel)))
                ((symbol-function 'frame-visible-p) (lambda (f) (eq f 'panel)))
                ((symbol-function 'frame-parent) (lambda (_) 'root))
                ((symbol-function 'active-minibuffer-window) (lambda () 'mini-win))
                ((symbol-function 'window-buffer) (lambda (_) (current-buffer)))
                ((symbol-function 'frame-parameter)
                 (lambda (_ name) (and (eq name 'child-frame-border-width) 8)))
                ((symbol-function 'frame-char-height) (lambda (&rest _) 20))
                ((symbol-function 'frame-char-width) (lambda (&rest _) 10))
                ((symbol-function 'minibuffer-window) (lambda (&rest _) 'mini-win))
                ((symbol-function 'window-pixel-height) (lambda (&rest _) 20))
                ((symbol-function 'frame-text-width) (lambda (&rest _) frame-width))
                ((symbol-function 'frame-native-width) (lambda (&rest _) frame-width))
                ((symbol-function 'frame-native-height) (lambda (&rest _) frame-height))
                ((symbol-function 'frame-text-height) (lambda (&rest _) frame-height))
                ((symbol-function 'frame-internal-border-width) (lambda (&rest _) 0))
                ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 0))
                ((symbol-function 'romacs-complete--mode-line-top)
                 (lambda (&rest _) mode-line))
                ((symbol-function 'romacs--resize-mini-window) (lambda () nil))
                ((symbol-function 'frame-position) (lambda (_) '(-1 . -1)))
                ((symbol-function 'set-frame-position)
                 (lambda (_ l top) (push (list l top) placed)))
                ((symbol-function 'set-frame-size) (lambda (&rest _) nil)))
        ;; Shrink parent frame (e.g. tiling split): mode line rises to 500.
        (setq frame-width 800 frame-height 540 mode-line 500)
        (romacs-complete--preview-resize 'root)
        (should placed)
        (let ((top (cadr (car placed))))
          ;; Outer bottom = top + height(20) + 2*border(16) = mode-line(500) - ch(20) = 480.
          (should (= (+ top 20 16) 480)))))))

(ert-deftest romacs-complete-bottom-prompt-refits-on-shorter-second-line ()
  "Adding a shorter second line leaves width unchanged yet still refits the layer."
  (with-temp-buffer
    (insert "Answer: a long first line")
    (let* ((romacs-complete-mode t)
           (romacs-complete-position 'bottom)
           (romacs-complete--layer 'panel)
           (romacs-complete--prompt-width nil)
           (romacs-complete--prompt-lines nil)
           (romacs-complete--prompt-height nil)
           (mini-height 20)
           (placements nil))
      (cl-letf (((symbol-function 'frame-live-p) (lambda (f) (eq f 'panel)))
                ((symbol-function 'frame-visible-p) (lambda (f) (eq f 'panel)))
                ((symbol-function 'frame-parent) (lambda (_) 'root))
                ((symbol-function 'frame-parameter)
                 (lambda (_ name) (and (eq name 'child-frame-border-width) 8)))
                ((symbol-function 'frame-char-height) (lambda (&rest _) 20))
                ((symbol-function 'frame-char-width) (lambda (&rest _) 10))
                ((symbol-function 'minibuffer-window) (lambda (&rest _) 'mini-win))
                ((symbol-function 'window-pixel-height) (lambda (&rest _) mini-height))
                ((symbol-function 'frame-text-width) (lambda (&rest _) 1600))
                ((symbol-function 'frame-native-width) (lambda (&rest _) 1600))
                ((symbol-function 'frame-text-height) (lambda (&rest _) 1000))
                ((symbol-function 'frame-internal-border-width) (lambda (&rest _) 0))
                ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 0))
                ((symbol-function 'romacs-complete--mode-line-top) (lambda (&rest _) 900))
                ((symbol-function 'string-pixel-width)
                 (lambda (str &rest _) (* 10 (length str))))
                ((symbol-function 'romacs--resize-mini-window)
                 (lambda ()
                   (let ((target (* 20 (count-lines (point-min) (point-max)))))
                     (when (/= target mini-height)
                       (setq mini-height target)
                       t))))
                ((symbol-function 'romacs-complete--place)
                 (lambda (frame rows)
                   (push (romacs-complete--placement frame rows) placements))))
        (romacs-complete--prompt-follow (current-buffer))
        (let ((initial-width romacs-complete--prompt-width)
              (initial-top (nth 1 (car placements))))
          (setq placements nil)
          ;; Append a shorter second line: width is unchanged, height doubles.
          (goto-char (point-max))
          (insert "\nhi")
          (romacs-complete--prompt-follow (current-buffer))
          (should (= romacs-complete--prompt-width initial-width))
          (should (= romacs-complete--prompt-lines 2))
          (should (= romacs-complete--prompt-height 40))
          (should placements)
          (let ((new-top (nth 1 (car placements)))
                (new-height (nth 3 (car placements))))
            (should (= new-height 40))
            (should (= (- initial-top new-top) 20))))))))

;; A batch Romacs has no child frames: the minibuffer is entered from
;; `input', standing for a focused input's window on the frame `composer',
;; which is anchored to `home' (`romacs-layer-anchor').

(defmacro romacs-complete-placement-tests--from-input (&rest body)
  "BODY with the minibuffer entered from `input', a window of the frame
`composer' anchored to `home', and `panel', the layer, over `home''s frame."
  (declare (indent 0))
  `(let* ((home (selected-window)) (root (selected-frame)) (input (split-window home nil 'left))
          (frame-of (symbol-function 'window-frame)) (param (symbol-function 'frame-parameter))
          (parent (symbol-function 'frame-parent)))
     (unwind-protect
         (cl-letf (((symbol-function 'minibuffer-selected-window) (lambda () input))
                   ((symbol-function 'window-frame) (lambda (&optional w) (if (eq w input) 'composer (funcall frame-of w))))
                   ((symbol-function 'frame-parameter)
                    (lambda (f p) (pcase f
                                    ('composer (and (eq p 'romacs-layer-anchor) home))
                                    ('panel (and (eq p 'child-frame-border-width) 8))
                                    (_ (funcall param f p)))))
                   ((symbol-function 'frame-parent) (lambda (&optional f) (if (eq f 'panel) root (funcall parent f))))
                   ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) 'chrome-bottom)))
           ,@body)
       (delete-window input))))

(ert-deftest romacs-complete-bottom-and-window-place-at-an-input-s-anchor ()
  "Entered from a focused input, `bottom' ends at the mode line of the
root window the input is anchored to, and `window' lies over that window."
  (romacs-complete-placement-tests--from-input
    (should (= (romacs-complete--mode-line-top root)
               (- (nth 3 (window-edges home nil nil t)) (window-mode-line-height home)
                  (window-bottom-divider-width home))))
    (pcase-let ((`(,left ,_ ,width ,height) (romacs-complete--window-placement 'panel 3)))
      (should (= left (car (window-edges home nil nil t))))
      (should (= width (max (frame-char-width root) (- (window-pixel-width home) 16))))
      (should (= height (+ (* 3 (frame-char-height root)) (window-pixel-height (minibuffer-window root))))))))

(ert-deftest romacs-complete-placement-without-a-root-window-falls-back ()
  "With no window the minibuffer came from, `bottom' ends where the
chrome's bottom layers end and `window' has no placement."
  (cl-letf (((symbol-function 'minibuffer-selected-window) #'ignore)
            ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) 'chrome-bottom)))
    (should (eq (romacs-complete--mode-line-top (selected-frame)) 'chrome-bottom))
    (should-not (romacs-complete--window-placement (selected-frame) 3))))

(ert-deftest romacs-complete-placement-local-media-only ()
  (let ((file (make-temp-file "recording" nil ".webm")))
    (unwind-protect
        (progn
          (should (eq 'media (car (romacs-complete--preview-image file (selected-frame) 20 8))))
          (should-not (romacs-complete--preview-image "/ssh:host:/a.mp4" (selected-frame) 20 8))
          (let ((romacs-media-extensions nil))
            (should-not (romacs-complete--preview-image file (selected-frame) 20 8))))
      (delete-file file))))

(ert-deftest romacs-complete-placement-retains-gif-until-selection-changes ()
  (with-temp-buffer
    (let ((romacs-complete--preview-buffer (buffer-name))
          (placement '((20 . 20) 20 8)))
      (cl-letf (((symbol-function 'romacs-popup-show) #'ignore)
                ((symbol-function 'image-multi-frame-p) (lambda (_) '(2 . 0.1))))
        (romacs-complete--preview-draw
         (list 'image :file "demo.gif" :type 'gif :max-width 120 :max-height 80) placement)
        (romacs-media-preview-toggle (current-buffer))
        (let* ((image (get-text-property (point-min) 'display))
               (timer (image-animate-timer image)))
          (should (timerp timer))
          (romacs-complete--preview-draw
           (list 'image :file "demo.gif" :type 'gif :max-width 90 :max-height 70) placement)
          (should (eq timer (image-animate-timer (get-text-property (point-min) 'display))))
          (should (= 90 (plist-get (cdr image) :max-width)))
          (romacs-complete--preview-draw '(media "other.mp4" 100 80) placement)
          (should-not (image-animate-timer image)))))))

(ert-deftest romacs-complete-question-clears-either-drawer ()
  (dolist (x '(6 810))
    (let ((romacs-complete-position 'top) placed)
      (cl-letf (((symbol-function 'frame-parent) (lambda (_) 'root))
                ((symbol-function 'visible-frame-list) (lambda () '(drawer)))
                ((symbol-function 'frame-parameter)
                 (lambda (_ param) (pcase param ('romacs-popup-kind 'drawer) ('child-frame-border-width 12))))
                ((symbol-function 'frame-position) (lambda (_) (cons x 6)))
                ((symbol-function 'frame-native-width) (lambda (f) (if (eq f 'root) 1400 584)))
                ((symbol-function 'frame-native-height) (lambda (_) 900))
                ((symbol-function 'frame-text-width) (lambda (_) 620))
                ((symbol-function 'frame-text-height) (lambda (_) 50))
                ((symbol-function 'romacs-complete--placement) (lambda (&rest _) '(390 104 620 50)))
                ((symbol-function 'set-frame-position) (lambda (_ left _) (setq placed left))))
        (romacs-complete--place 'panel 0)
        (should (and placed (>= placed 0) (<= (+ placed 644) 1400)))
        (should (or (<= (+ placed 644) x) (>= placed (+ x 584))))))))

;; The panel over a box, on a frame 600 pixels high with lines of 25.  Defects:
;; it moves off the field it opened over as what is typed draws the page anew,
;; as its rows have no room below, or where a frame of another size had it; or
;; it is not as high as the field, which shows behind it.

(defvar romacs-complete-placement-tests--outer nil "The panel's outer edges: (LEFT TOP WIDTH HEIGHT).")

(defmacro romacs-complete-placement-tests--in-prompt (&rest body)
  "BODY in a prompt, its panel at `romacs-complete-placement-tests--outer'."
  (declare (indent 0) (debug t))
  `(let ((border 1) (romacs-complete-placement-tests--outer (list 0 0 0 0)) (romacs-complete--looks nil)
         (romacs-complete--layer 'panel) (romacs-complete-count 12) (romacs-complete-file-preview nil))
     (cl-letf (((symbol-function 'frame-parent) (lambda (&rest _) 'root))
               ((symbol-function 'frame-live-p) (lambda (frame) (eq frame 'panel)))
               ((symbol-function 'frame-visible-p) (lambda (frame) (eq frame 'panel)))
               ((symbol-function 'frame-parameter) (lambda (_ name) (and (eq name 'child-frame-border-width) border)))
               ((symbol-function 'modify-frame-parameters)
                (lambda (_ parameters) (setq border (alist-get 'child-frame-border-width parameters))))
               ((symbol-function 'romacs-complete--frame) (lambda () (romacs-complete--look 'panel) 'panel))
               ((symbol-function 'frame-char-height) (lambda (&rest _) 25))
               ((symbol-function 'frame-char-width) (lambda (&rest _) 10))
               ((symbol-function 'frame-native-width) (lambda (&rest _) 1000))
               ((symbol-function 'frame-native-height) (lambda (&rest _) 600))
               ((symbol-function 'frame-text-width) (lambda (&rest _) 1000))
               ((symbol-function 'frame-text-height) (lambda (&rest _) 600))
               ((symbol-function 'frame-internal-border-width) (lambda (&rest _) 0))
               ((symbol-function 'frame-position) (lambda (&rest _) nil))
               ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 0))
               ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) 600))
               ((symbol-function 'romacs-popup-clear-drawers) (lambda (_ left _) left))
               ((symbol-function 'minibuffer-window) (lambda (&rest _) 'mini))
               ((symbol-function 'window-pixel-height) (lambda (&rest _) 25))
               ((symbol-function 'romacs--resize-mini-window) #'ignore)
               ((symbol-function 'set-frame-position)
                (lambda (_ left top) (setcar romacs-complete-placement-tests--outer left)
                  (setcar (cdr romacs-complete-placement-tests--outer) top)))
               ((symbol-function 'set-frame-size)
                (lambda (_ width height &rest _)
                  (setcdr (cdr romacs-complete-placement-tests--outer)
                          (list (+ width (* 2 border)) (+ height (* 2 border)))))))
       (with-temp-buffer ,@body))))

(defun romacs-complete-placement-tests--placed (rows)
  "The panel's outer edges once it shows as many of ROWS candidates as it may."
  (romacs-complete--place (romacs-complete--frame) (min rows (romacs-complete--rows)))
  romacs-complete-placement-tests--outer)

(ert-deftest romacs-complete-panel-stays-on-the-box-it-is-given ()
  "With glass, whose border is the box's room, and without."
  (dolist (romacs-layer-glass '(t nil))
    (romacs-complete-placement-tests--in-prompt
      (let ((place '(34 59 900 57 14)) (asked 0))
        (setq-local romacs-complete-position (lambda () (incf asked) place))
        ;; Alone the input is the box, and candidates only add to its foot.
        (should (equal (romacs-complete-placement-tests--placed 0) '(34 59 900 57)))
        (setq place '(34 450 900 57 14))
        (should (equal (take 3 (romacs-complete-placement-tests--placed 3)) '(34 59 900)))
        (should (= asked 1))
        ;; What ends a read has it asked again.  There all have no room.
        (romacs-complete--prompt-clear-metrics)
        (should (= (romacs-complete--rows) (if romacs-layer-glass 3 4)))
        (pcase-let ((`(,left ,top ,width ,height) (romacs-complete-placement-tests--placed 12)))
          (should (equal (list left top width) '(34 450 900)))
          (should (<= 100 height 150)))
        ;; Nor has even one here.
        (setq place '(34 540 900 57 14))
        (romacs-complete--prompt-clear-metrics)
        (pcase-let ((`(,left ,top ,width ,height) (romacs-complete-placement-tests--placed 12)))
          (should (equal (list left top width) '(34 540 900)))
          (should (<= 57 height 60)))))))

(ert-deftest romacs-complete-box-is-its-own-prompt-s ()
  "A resize, which another buffer's turn sees, moves its panel to where the box
is then, and so does the end of a prompt entered from it."
  (let ((romacs-layer-glass t) (place '(34 59 900 57 14)))
    (romacs-complete-placement-tests--in-prompt
      (let ((prompt (current-buffer)))
        (setq-local romacs-complete-position (lambda () place)
                    romacs-complete--input t
                    romacs-complete--lines (make-list 12 "row"))
        (should (equal (romacs-complete-placement-tests--placed 0) '(34 59 900 57)))
        (cl-letf (((symbol-function 'active-minibuffer-window) (lambda () 'mini))
                  ((symbol-function 'window-buffer) (lambda (&rest _) prompt)))
          (setq place '(34 450 700 57 14))
          (with-temp-buffer (romacs-complete--preview-resize 'root)))
        (should (equal (take 3 romacs-complete-placement-tests--outer) '(34 450 700)))
        (setq place '(34 300 500 57 14))
        (cl-letf (((symbol-function 'romacs-complete--outer-panel) (lambda (_) (cons prompt 'candidates)))
                  ((symbol-function 'romacs-complete--release-candidates) #'ignore)
                  ((symbol-function 'romacs-complete--show)
                   (lambda (_ rows &rest _) (romacs-complete-placement-tests--placed rows))))
          (with-temp-buffer
            (should (equal (take 2 (romacs-complete-placement-tests--placed 0)) '(190 66)))
            (romacs-complete--minibuffer-exit)))
        (should (equal (take 3 romacs-complete-placement-tests--outer) '(34 300 500)))))))

(provide 'romacs-complete-placement-tests)
;;; romacs-complete-placement-tests.el ends here
