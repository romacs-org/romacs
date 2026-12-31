;;; rmc-test-ask.el --- Type at a question in a test  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keys go through the real reader, and the help shows in a real child
;; frame, which a batch Romacs makes once it has a maker of frames.

;;; Code:

(require 'cl-lib)
(require 'rmc)
(require 'romacs-popup)

(defvar rmc-tests--rows 100
  "The rows a card has room for under a question at the frame's top.
A batch frame, 25 rows of a pixel, has none.")

(defvar rmc-tests--card-columns 60
  "The columns of a card's window, which a batch frame has not.")

(defun rmc-tests--cards ()
  "The texts of the cards that show."
  (mapcar (lambda (layer) (with-current-buffer (plist-get layer :buffer) (buffer-string)))
          (seq-filter (lambda (layer) (eq (plist-get layer :kind) 'card)) (romacs-layers))))

(defun rmc-tests--plain (text)
  "TEXT as it reads: the space that keeps a key with its name is one."
  (string-replace "\u00a0" " " (substring-no-properties text)))

(defun rmc-tests--shown ()
  "The current buffer's text as it shows, a bar for the text cursor at its end.
What is hidden is not in it, the strings are."
  (concat (mapconcat (lambda (pos)
                       (concat (mapconcat (lambda (over) (if (= (overlay-start over) pos) (or (overlay-get over 'before-string) "") ""))
                                          (overlays-in pos (1+ pos)))
                               (let ((shown (get-char-property pos 'display)))
                                 (cond ((invisible-p pos) "") ((stringp shown) shown) (t (string (char-after pos)))))))
                     (number-sequence (point-min) (1- (point-max))))
          (mapconcat (lambda (over)
                       (mapconcat (lambda (char) (if (get-text-property 0 'cursor char) "|" char))
                                  (mapcar (lambda (at) (substring (overlay-get over 'after-string) at (1+ at)))
                                          (number-sequence 0 (1- (length (overlay-get over 'after-string)))))))
                     (overlays-in (point-min) (point-max)))))

(defun rmc-tests--state ()
  "The windows' places, the selected one, the cards' texts and the minibuffer's."
  (list (mapcar #'window-edges (window-list nil 'no-minibuffer)) (selected-window) (rmc-tests--cards)
        (and (minibufferp) (rmc-tests--plain (rmc-tests--shown)))))

(defvar rmc-tests--asker #'read-multiple-choice "What asks the questions.")

(defun rmc-tests--ask (keys &rest question)
  "Type KEYS at QUESTION, the arguments of `rmc-tests--asker'.
Return (ANSWER BEFORE DURING AFTER), the last three `rmc-tests--state':
DURING those at each <f8>, the oldest first."
  (let ((map (make-sparse-keymap)) (old (current-global-map)) (body (symbol-function 'window-body-width)) answer before during)
    (set-keymap-parent map old)
    (define-key map [f7] (lambda () (interactive)
                           (setq answer (condition-case nil (apply rmc-tests--asker question) (quit 'quit)))))
    (define-key map [f8] (lambda () (interactive) (push (rmc-tests--state) during)))
    (save-window-excursion
      (delete-other-windows)
      (split-window-right)
      (setq before (rmc-tests--state))
      (cl-letf (((symbol-function 'display-graphic-p) #'always)
                ((symbol-function 'window-body-width)
                 (lambda (&optional window how)
                   (if (and window (buffer-local-value 'rmc--card (window-buffer window))) rmc-tests--card-columns (funcall body window how))))
                ((symbol-function 'frame-creation-function) #'romacs--create-frame)
                ((symbol-function 'romacs-chrome-bottom)
                 (lambda (&rest _) (+ (romacs-chrome-top) rmc--card-gap rmc--card-air romacs-layer-margin (* 2 romacs-layer--toast-padding) rmc-tests--rows))))
        (unwind-protect
            (progn (use-global-map map)
                   (execute-kbd-macro (vconcat [f7] keys)))
          (use-global-map old)))
      (list answer before (nreverse during) (rmc-tests--state)))))

(defun rmc-tests--ask-wide (&rest question)
  "`rmc-tests--ask' QUESTION with room for more than its one row."
  (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(60 . 30))))
    (apply #'rmc-tests--ask question)))

(provide 'rmc-test-ask)
;;; rmc-test-ask.el ends here
