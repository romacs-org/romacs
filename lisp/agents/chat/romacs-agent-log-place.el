;;; romacs-agent-log-place.el --- Where a chat's windows were, past a restart  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; A restored chat is drawn afresh when a window first shows it: from the
;; harness log where it was drawn live before, with other earlier turns and
;; with what came meanwhile.  No position, line number or record number
;; holds across that, the text of a line does: a place is a line's text and
;; how many lines after it say the same.

;;; Code:

(require 'romacs-agent-log-source)

(defvar-local romacs-agent-log-place--carried nil
  "Where a restored chat's windows were, until it is drawn
\(`romacs-agent-log-places').")

(defun romacs-agent-log-place--same (text)
  "A regexp for a whole line of TEXT."
  (concat "^" (regexp-quote text) "$"))

(defun romacs-agent-log-place--at (pos)
  "POS as (TEXT LATER DOWN COLUMN): the nearest line at or above it that
says something, the number of lines after it that say the same, and POS's
line and column from it."
  (save-excursion
    (goto-char pos)
    (let ((case-fold-search nil) (column (- pos (pos-bol))) (down 0))
      (while (and (not (bobp)) (progn (forward-line 0) (looking-at-p "[ \t]*$")) (not (bobp)))
        (forward-line -1)
        (cl-incf down))
      (let ((text (buffer-substring-no-properties (pos-bol) (pos-eol))))
        (end-of-line)
        (list text (how-many (romacs-agent-log-place--same text) (point) romacs-agent-log--end) down column)))))

(defun romacs-agent-log-place--find (place)
  "The position of PLACE (`romacs-agent-log-place--at'), or nil when its
line is not drawn."
  (pcase-let ((`(,text ,later ,down ,column) place) (case-fold-search nil))
    (save-excursion
      (goto-char romacs-agent-log--end)
      (when (re-search-backward (romacs-agent-log-place--same text) nil t (1+ later))
        (forward-line down)
        (min (+ (point) column) (pos-eol))))))

(defun romacs-agent-log-places ()
  "Where each window on this chat is, (START . POINT) or nil for one at
the chat's end; nil when none is elsewhere.  A chat still to be drawn says
what it was restored with."
  (if (not (eq romacs-agent-log--filled t)) romacs-agent-log-place--carried
    (let ((places (mapcar (lambda (window)
                            (unless (or (>= (window-point window) romacs-agent-log--end)
                                        (pos-visible-in-window-p romacs-agent-log--end window))
                              (cons (romacs-agent-log-place--at (window-start window))
                                    (romacs-agent-log-place--at (window-point window)))))
                          (get-buffer-window-list nil nil t))))
      (and (remq nil places) places))))

(defun romacs-agent-log-place-carry (places)
  "Show the chat's windows at PLACES once it is drawn."
  (setq romacs-agent-log-place--carried places))

(defun romacs-agent-log--show-end (window)
  "WINDOW at the chat's end, its composer, on its bottom line."
  (with-selected-window window
    (goto-char (point-max))
    (recenter -1)))

(defun romacs-agent-log-place-show ()
  "Show the chat, drawn now, where its windows were, each at its end where
they were there or that is not drawn."
  (let ((places romacs-agent-log-place--carried))
    (setq romacs-agent-log-place--carried nil)
    (dolist (window (get-buffer-window-list nil nil t))
      (let* ((place (pop places))
             (start (and place (romacs-agent-log-place--find (car place)))))
        (if (null start) (romacs-agent-log--show-end window)
          (set-window-start window start)
          (set-window-point window (or (romacs-agent-log-place--find (cdr place)) start)))))))

(provide 'romacs-agent-log-place)
;;; romacs-agent-log-place.el ends here
