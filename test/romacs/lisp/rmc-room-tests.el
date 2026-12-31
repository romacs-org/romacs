;;; rmc-room-tests.el --- The help of a question over an open list  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A question and its help are drawn over a completion list in frames of many
;; heights.  Text is 10 by 25 pixels, and a header ends at 42.

;;; Code:

(require 'ert)
(require 'rmc)
(require 'romacs-popup)

(defvar rmc-room-tests--frame '(800 . 340) "The width and height of the frame.")
(defvar rmc-room-tests--list nil "The frame of the open list.")

(defconst rmc-room-tests--choices
  '((?y "yes" "Load the newer text") (?n "no" "Keep the copy in memory") (?v "view" "Compare the revisions")))

(defconst rmc-room-tests--before
  '((top (200 . 6) (212 . 5) (609 . 2) (665 . 1))
    (center (200 . 6) (212 . 5) (593 . 3) (620 . 2) (720 . 1)))
  "The pages of the help from each height on, when over a list it had two rows.")

(defun rmc-room-tests--size (&rest _)
  "The pixels of this buffer's text."
  (let ((lines (split-string (buffer-string) "\n")))
    (cons (* 10 (apply #'max (mapcar #'string-width lines))) (* 25 (length lines)))))

(defun rmc-room-tests--open-list (at)
  "Show a list as high as completion has it AT the frame's `top' or `center'."
  (pcase-let* ((`(,width . ,height) rmc-room-tests--frame)
               (high (if (< height 400) 54 (max 67 (round (* 0.11 height)))))
               (edges (if (eq at 'top) 26 20)) (rows (min 13 (/ (- height edges (if (eq at 'top) high 0)) 25))) (tall (+ edges (* 25 rows)))
               (list (romacs-layer-show (get-buffer-create " *list*") :position '(pixel 0 0) :columns 8 :lines 2))
               (border (- (frame-pixel-width list) (frame-text-width list))) (left (/ (- width 620) 2)) (top (if (eq at 'top) high (/ (- height tall) 2))))
    (set-frame-size list (- 620 border) (- tall border) t)
    (set-frame-position list left top)
    (should (equal (romacs-layer--box list) (list left top (+ left 620) (+ top tall))))
    (setq rmc-room-tests--list list)))

(defun rmc-room-tests--pages (at)
  "The pages of a question's help over a list AT its place, or nil without help."
  (setq rmc-room-tests--list nil)
  (rmc-room-tests--open-list at)
  (let ((card (generate-new-buffer " *card*")) (prompt "Use the newer revision?"))
    (unwind-protect
        (let ((say (rmc--say-in-toast prompt rmc-room-tests--choices)))
          (funcall say nil)
          (rmc--show-card card `(,prompt ,rmc-room-tests--choices . "A newer revision of the reading list is on disk.") ?? say nil)
          (when (romacs-popup-kind-p 'card card)
            (with-current-buffer card
              (goto-char (point-min))
              (if (re-search-forward "1/\\([0-9]+\\)" nil t) (string-to-number (match-string 1)) 1))))
      (with-current-buffer card (setq rmc--card nil))
      (kill-buffer card)
      (romacs-layer-question nil))))

(defmacro rmc-room-tests--with-frame (&rest body)
  "Run BODY in a frame as `rmc-room-tests--frame' has it."
  (declare (indent 0) (debug t))
  `(let ((wide (symbol-function 'frame-native-width)) (high (symbol-function 'frame-native-height))
         (romacs-layer--toasts nil) (romacs-layer-toast-position 'frame))
     (cl-letf (((symbol-function 'display-graphic-p) #'always) ((symbol-function 'minibuffer-depth) (lambda () 1))
               ((symbol-function 'frame-creation-function) #'romacs--create-frame)
               ((symbol-function 'romacs--minibuffer-host) (lambda (&rest _) rmc-room-tests--list))
               ((symbol-function 'frame-char-width) (lambda (&rest _) 10)) ((symbol-function 'frame-char-height) (lambda (&rest _) 25))
               ((symbol-function 'buffer-text-pixel-size) #'rmc-room-tests--size)
               ((symbol-function 'window-text-pixel-size) (lambda (window &rest _) (with-current-buffer (window-buffer window) (rmc-room-tests--size))))
               ((symbol-function 'romacs-popup-room) (lambda (_) (cons (- (/ (car rmc-room-tests--frame) 10) 6) (/ (cdr rmc-room-tests--frame) 25))))
               ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 42))
               ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) (- (cdr rmc-room-tests--frame) 6)))
               ((symbol-function 'frame-native-width)
                (lambda (&optional frame) (if (and frame (frame-parent frame)) (funcall wide frame) (car rmc-room-tests--frame))))
               ((symbol-function 'frame-native-height)
                (lambda (&optional frame) (if (and frame (frame-parent frame)) (funcall high frame) (cdr rmc-room-tests--frame)))))
       (unwind-protect (progn ,@body)
         (when (get-buffer " *list*") (kill-buffer " *list*"))))))

;; Red when help over a list is cut into pages though the frame has room for more of it.
;; This holds for frames 800 and 960 wide: one of 310 can have a page more at some heights.
(ert-deftest rmc-help-has-no-more-pages-in-a-higher-frame ()
  (rmc-room-tests--with-frame
    (dolist (width '(800 960))
      (pcase-dolist (`(,at . ,before) rmc-room-tests--before)
        (let (last)
          (dolist (height (number-sequence 200 1000 20))
            (setq rmc-room-tests--frame (cons width height))
            (let ((pages (rmc-room-tests--pages at)))
              (ert-info ((format "%s %dx%d: %s pages, %s in a lower frame" at width height pages last))
                (should pages)
                (should (<= pages (cdr (seq-find (lambda (from) (>= height (car from))) (reverse before)))))
                ;; Below 240 the question's move to the top costs its help about a row (216-237 px).
                (when (> height 240) (should (<= pages last))))
              (setq last pages))))))))

(provide 'rmc-room-tests)
;;; rmc-room-tests.el ends here
