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
;;
;; A window follows the chat's end while its point is there.  A reader who
;; scrolls up, however little, takes point off it, and what the chat says
;; meanwhile leaves the window alone.  Scrolling down until all of the end
;; shows, a key typed in the composer and the commands that go there put
;; point back.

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

(defun romacs-agent-log-foot--below (window &optional height)
  "The pixels WINDOW, or one HEIGHT pixels high in its place, shows below
the chat's end, negative where it goes on."
  (let ((room (+ (or height (window-body-height window t)) (window-vscroll window t))))
    ;; Measured no further than the window shows.
    (- room (cdr (window-text-pixel-size window (window-start window) (point-max) nil (1+ room))))))

(defun romacs-agent-log-foot-settle (window &optional _start)
  "Move the chat's end, where WINDOW's point is, down to WINDOW's bottom.
A window that starts at a whole row leaves up to a row there, more or less
as the composer's height is, and the last words stood as much further from
it."
  (when (and romacs-agent-log--floating (= (window-point window) (point-max)))
    (let ((below (romacs-agent-log-foot--below window)))
      (when (> below 0) (romacs-scroll-pixels (- below) window t)))))

(defun romacs-agent-log-foot--ended-p (window)
  "Whether the chat's end was at WINDOW's bottom before its size changed:
where point is there, or the text ended there.  Rows of another width say
only whether the end showed."
  (or (= (window-point window) (point-max))
      (and (eq (window-old-buffer window) (current-buffer))
           (if (= (window-old-body-pixel-width window) (window-body-width window t))
               (= 0 (romacs-agent-log-foot--below window (window-old-body-pixel-height window)))
             (= (window-end window) (point-max))))))

(defun romacs-agent-log-foot-resized (window)
  "Keep the chat's end at the bottom of WINDOW, which has a new size.
A `window-size-change-functions' hook."
  (when (and romacs-agent-log--floating (romacs-agent-log-foot--ended-p window))
    (romacs-agent-log-foot--put-end window)))

(defun romacs-agent-log-foot-scrolled (window &optional _start)
  "WINDOW starts elsewhere: as the chat grows its end stays down, and a
reader who scrolls leaves that end or is back there.
A `window-scroll-functions' hook."
  (when romacs-agent-log--floating
    (cond ((= (window-point window) (point-max)) (romacs-agent-log-foot-settle window))
          ((not (and (symbolp this-command) (get this-command 'scroll-command))))
          ((pos-visible-in-window-p (point-max) window) (set-window-point window (point-max)))
          ;; What the chat says next goes before the rows that end its page,
          ;; or before its last newline, and takes a point after it along.
          ((when-let* ((last (max (point-min) (1- romacs-agent-log--end)))
                       ((> (window-point window) last))
                       ((pos-visible-in-window-p last window)))
             (set-window-point window last))))))

(defun romacs-agent-log-foot-at-end-p (window)
  "Whether WINDOW shows the chat's end, or point is below what it says."
  (or (>= (window-point window) (or romacs-agent-log--input (point-max)))
      (pos-visible-in-window-p (point-max) window)))

(defun romacs-agent-log-foot-setup ()
  "Keep the end of the current chat down as it grows and its windows do."
  (add-hook 'window-scroll-functions #'romacs-agent-log-foot-scrolled nil t)
  ;; Once `romacs-agent-log-fit' gave the text its new width.
  (add-hook 'window-size-change-functions #'romacs-agent-log-foot-resized t t))

(defun romacs-agent-log-foot-show-end (window)
  "WINDOW at the chat's end, its composer, at its bottom."
  (with-selected-window window
    (goto-char (point-max))
    ;; From its last row, which can be as tall as the window or taller.
    (set-window-start nil (pos-bol) t)
    (set-window-vscroll nil 0 t)
    (romacs-scroll-pixels (- (cdr (window-text-pixel-size nil (pos-bol) (point-max))) (window-body-height nil t))
                          nil t)))

(defun romacs-agent-log-foot--put-end (window)
  "Put the chat's end at WINDOW's bottom and leave point where it is."
  (let ((at (window-point window)))
    (romacs-agent-log-foot-show-end window)
    (set-window-point window at)))

(defun romacs-agent-log-foot--at-end (windows)
  "Those of WINDOWS that show this chat's end."
  (seq-filter (lambda (window)
                (and (window-live-p window) (eq (window-buffer window) (current-buffer))
                     (romacs-agent-log-foot-at-end-p window)))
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
            (mapc #'romacs-agent-log-foot--put-end ended)))))))

(provide 'romacs-agent-log-foot)
;;; romacs-agent-log-foot.el ends here
