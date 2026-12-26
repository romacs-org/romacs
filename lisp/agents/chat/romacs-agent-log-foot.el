;;; romacs-agent-log-foot.el --- The room a chat leaves its composer  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A floating composer covers the last rows of its chat's window.  In that
;; window the page ends in one row as high as that: at its end, all above is
;; clear of it.  The composer says how much it covers of which window as it
;; grows, shrinks, moves and hides (`romacs-input-session-cover-fn').  The
;; text stays the same, only that row's height does not, so a window that
;; shows no end of it never moves, and the chat's other windows end in a
;; plain row.

;;; Code:

(require 'romacs-agent-log-core)

(defvar-local romacs-agent-log-foot--covered nil
  "The window this chat's composer covers the foot of, and by how many
pixels, (WINDOW . PIXELS); nil when it covers none.")
(defvar-local romacs-agent-log-foot--overlay nil
  "The overlay that makes the chat's last row as high as that.")
;; The composer stays as a chat's mode starts anew.
(put 'romacs-agent-log-foot--covered 'permanent-local t)
(put 'romacs-agent-log-foot--overlay 'permanent-local t)

(defconst romacs-agent-log-foot-row " "
  "The row that ends a floating chat's page.")

(defun romacs-agent-log-foot-place ()
  "Lay the foot over the chat's last character, its row's."
  (when romacs-agent-log-foot--overlay
    (let ((end (1+ (buffer-size))))
      (if (or (null romacs-agent-log-foot--covered) (= end 1))
          (delete-overlay romacs-agent-log-foot--overlay)
        (move-overlay romacs-agent-log-foot--overlay (1- end) end (current-buffer))))))

(defun romacs-agent-log-foot--below (window)
  "The pixels WINDOW shows below the chat's end, 0 where it goes on."
  (let ((room (+ (window-body-height window t) (window-vscroll window t))))
    ;; Measured no further than the window shows.
    (- room (min room (cdr (window-text-pixel-size window (window-start window) (point-max) nil room))))))

(defun romacs-agent-log-foot-settle (window &optional _start)
  "Move the chat's end, where WINDOW's point is, down to WINDOW's bottom.
A window that starts at a whole row leaves up to a row there, more or less
as the composer's height is, and the last words stood as much further from
it."
  (when (and romacs-agent-log--floating (= (window-point window) (point-max)))
    (let ((below (romacs-agent-log-foot--below window)))
      (when (> below 0) (romacs-scroll-pixels (- below) window t)))))

(defun romacs-agent-log-foot-setup ()
  "Keep the end of the current chat down as it grows and its windows do."
  (add-hook 'window-scroll-functions #'romacs-agent-log-foot-settle nil t)
  ;; Once `romacs-agent-log-fit' gave the text its new width.
  (add-hook 'window-size-change-functions #'romacs-agent-log-foot-settle t t))

(defun romacs-agent-log-foot-show-end (window)
  "WINDOW at the chat's end, its composer, at its bottom."
  (with-selected-window window
    (goto-char (point-max))
    ;; From its last row, which can be as tall as the window or taller.
    (set-window-start nil (pos-bol) t)
    (set-window-vscroll nil 0 t)
    (romacs-scroll-pixels (- (cdr (window-text-pixel-size nil (pos-bol) (point-max))) (window-body-height nil t))
                          nil t)))

(defun romacs-agent-log-foot--at-end (windows)
  "Those of WINDOWS that show this chat's end."
  (seq-filter (lambda (window)
                (and (window-live-p window) (eq (window-buffer window) (current-buffer))
                     (pos-visible-in-window-p (point-max) window)))
              (delete-dups windows)))

(defun romacs-agent-log-foot-cover (window pixels)
  "The composer covers PIXELS at the foot of WINDOW from now on, of no
window when nil.  The last words stand half a line clear of it, which is
more in a larger font.  WINDOW and the one it covered stay at the chat's
end if they are there, point where it is; no other is touched."
  (let ((covered (and window (cons window pixels))) (before romacs-agent-log-foot--covered))
    (unless (equal covered before)
      (setq romacs-agent-log-foot--covered covered)
      (when (and romacs-agent-log--floating romacs-agent-log--input (marker-position romacs-agent-log--input))
        (save-restriction
          (widen)
          (let ((ended (romacs-agent-log-foot--at-end (list window (car before)))))
            (when covered
              (unless romacs-agent-log-foot--overlay
                (setq romacs-agent-log-foot--overlay (make-overlay 1 1 nil t)))
              (overlay-put romacs-agent-log-foot--overlay 'window window)
              (overlay-put romacs-agent-log-foot--overlay 'display
                           `(space :width (1) :height ,(+ 0.5 (/ (float pixels) (frame-char-height))))))
            (romacs-agent-log-foot-place)
            (dolist (window ended)
              (let ((at (window-point window)))
                (romacs-agent-log-foot-show-end window)
                (set-window-point window at)))))))))

(provide 'romacs-agent-log-foot)
;;; romacs-agent-log-foot.el ends here
