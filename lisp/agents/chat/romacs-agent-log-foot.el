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

(defun romacs-agent-log-foot-end ()
  "The end of the current chat, nil where a narrowing hides it."
  (and (= (point-max) (1+ (buffer-size))) (point-max)))

(defun romacs-agent-log-foot-shows-p (window)
  "Whether WINDOW shows the whole end of its chat, the current buffer."
  (when-let* ((end (romacs-agent-log-foot-end)))
    (pos-visible-in-window-p end window)))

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
  (when (and romacs-agent-log--floating (eql (window-point window) (romacs-agent-log-foot-end)))
    (let ((below (romacs-agent-log-foot--below window)))
      (when (> below 0) (romacs-scroll-pixels (- below) window t)))))

(defun romacs-agent-log-foot--ended-p (window)
  "Whether the chat's end was at WINDOW's bottom before its size changed:
where point is there, or the text ended there.  Rows of another width say
only whether the end showed."
  (when-let* ((end (romacs-agent-log-foot-end)))
    (or (= (window-point window) end)
        (and (eq (window-old-buffer window) (current-buffer))
             (if (= (window-old-body-pixel-width window) (window-body-width window t))
                 (= 0 (romacs-agent-log-foot--below window (window-old-body-pixel-height window)))
               (= (window-end window) end))))))

(defun romacs-agent-log-foot-resized (window)
  "Keep the chat's end at the bottom of WINDOW, which has a new size.
A `window-size-change-functions' hook."
  (when (and romacs-agent-log--floating (romacs-agent-log-foot--ended-p window))
    (romacs-agent-log-foot--put-end window)))

(defun romacs-agent-log-foot--after-scroll (following moved shows used)
  "What a window does whose reader scrolled it, or that starts elsewhere.
FOLLOWING is whether its point is at the chat's end, MOVED the way the
reader took the window, `up', `down', t where that is not known and nil
where they took it nowhere; SHOWS whether it shows the whole end, USED
whether point marks a region or a search.  The answer is `follow', to
keep the end down, `leave', `return' or nil, to stay."
  (cond ((eq moved t) nil)
        (following (if (and (eq moved 'up) (not shows)) 'leave 'follow))
        ((null moved) nil)
        ((not shows) 'leave)
        ((and (eq moved 'down) (not used)) 'return)))

(defun romacs-agent-log-foot--remember (window)
  "Remember where WINDOW is, for the way its reader takes it next."
  (let ((place (or (window-parameter window 'romacs-agent-log-foot-place) (list (make-marker) (make-marker) 0)))
        (start (window-start window)) (chat (window-buffer window)))
    ;; Two markers, a character apart until that is erased.
    (set-marker (nth 0 place) start chat)
    (set-marker (nth 1 place) (1+ start) chat)
    (setf (nth 2 place) (window-vscroll window t))
    (set-window-parameter window 'romacs-agent-log-foot-place place))
  (romacs-agent-log-foot--note-reader window))

(defvar-local romacs-agent-log-foot--readers nil
  "The windows seen away from this chat's end: known without a search of
all windows, for what is asked as the chat streams.")

(defun romacs-agent-log-foot--away-p (window)
  "Whether WINDOW shows this chat with its point before what it says last."
  (and (window-live-p window) (eq (window-buffer window) (current-buffer))
       romacs-agent-log--end (< (window-point window) romacs-agent-log--end)))

(defun romacs-agent-log-foot--note-reader (window)
  "Remember WINDOW as a reader's if it is away from the chat's end."
  (when (and (not (memq window romacs-agent-log-foot--readers)) (romacs-agent-log-foot--away-p window))
    (push window romacs-agent-log-foot--readers)))

(defun romacs-agent-log-foot--moved-point ()
  "Note where a command left the reader.  A `post-command-hook'."
  (when (eq (window-buffer) (current-buffer)) (romacs-agent-log-foot--note-reader (selected-window))))

(defun romacs-agent-log-foot-readers ()
  "The windows on this chat whose reader is away from its end."
  (when romacs-agent-log-foot--readers
    (setq romacs-agent-log-foot--readers (seq-filter #'romacs-agent-log-foot--away-p romacs-agent-log-foot--readers))))

(defun romacs-agent-log-foot-start (window start &optional noforce pixels)
  "Start WINDOW at START in its chat, PIXELS further down where given.
NOFORCE is as for `set-window-start'.  All that moves a chat's window but
its reader does it here: the next scroll goes from where this puts it."
  (set-window-start window start noforce)
  (when pixels
    (set-window-vscroll window 0 t)
    (romacs-scroll-pixels pixels window noforce))
  (romacs-agent-log-foot--remember window))

(defun romacs-agent-log-foot--moved (window)
  "The way WINDOW's reader took it since it was last remembered, as
`romacs-agent-log-foot--after-scroll' has it.  The command says only that
it scrolls: one that finds point its place, as \\[recenter-top-bottom], does not.
Where it was is not known once that text is erased."
  (when (and (symbolp this-command) (get this-command 'scroll-command))
    (pcase-let ((`(,start ,next ,vscroll) (window-parameter window 'romacs-agent-log-foot-place)))
      (or (null start) (not (eq (marker-buffer start) (current-buffer))) (= start next)
          (let ((by (- (window-start window) start)))
            (when (= by 0) (setq by (- (window-vscroll window t) vscroll)))
            (cond ((< by 0) 'up) ((> by 0) 'down)))))))

(defun romacs-agent-log-foot--leave (window)
  "Take WINDOW's point off the rows that end the page.
What the chat says next goes before them, or before its last newline, and
would take point along."
  (let ((last (max (point-min) (1- romacs-agent-log--end))))
    (when (and (> (window-point window) last) (pos-visible-in-window-p last window))
      (set-window-point window last))))

(defun romacs-agent-log-foot-scrolled (window &optional _start)
  "WINDOW starts elsewhere: as the chat grows its end stays down, and a
reader who scrolls leaves that end or is back there.
A `window-scroll-functions' hook."
  (when romacs-agent-log--floating
    (let ((end (romacs-agent-log-foot-end)) (moved (romacs-agent-log-foot--moved window)))
      (pcase (romacs-agent-log-foot--after-scroll
              (eql (window-point window) end) moved
              (and moved (romacs-agent-log-foot-shows-p window)) (or (region-active-p) (bound-and-true-p isearch-mode)))
        ('follow (romacs-agent-log-foot-settle window))
        ('leave (romacs-agent-log-foot--leave window))
        ('return (set-window-point window end))))
    (romacs-agent-log-foot--remember window)))

(defun romacs-agent-log-foot-at-end-p (window)
  "Whether WINDOW shows the chat's end, or point is below what it says."
  (or (>= (window-point window) (or romacs-agent-log--input (1+ (buffer-size))))
      (romacs-agent-log-foot-shows-p window)))

(defun romacs-agent-log-foot-setup ()
  "Keep the end of the current chat down as it grows and its windows do."
  (add-hook 'window-scroll-functions #'romacs-agent-log-foot-scrolled nil t)
  (add-hook 'post-command-hook #'romacs-agent-log-foot--moved-point nil t)
  ;; Once `romacs-agent-log-fit' gave the text its new width.
  (add-hook 'window-size-change-functions #'romacs-agent-log-foot-resized t t))

(defun romacs-agent-log-foot-show-end (window)
  "WINDOW at the chat's end, its composer, at its bottom."
  (with-selected-window window
    (goto-char (point-max))
    ;; From its last row, which can be as tall as the window or taller.
    (romacs-agent-log-foot-start
     window (pos-bol) t
     (- (cdr (window-text-pixel-size nil (pos-bol) (point-max))) (window-body-height nil t)))))

(defun romacs-agent-log-foot--put-end (window)
  "Put the chat's end at WINDOW's bottom and leave point where it is."
  (let ((at (window-point window)))
    (romacs-agent-log-foot-show-end window)
    (set-window-point window at)))

(defun romacs-agent-log-foot-shrank (at)
  "What shows of the chat before AT became less: keep the end down in the
windows that follow it and begin before that."
  (when romacs-agent-log--floating
    (dolist (window (get-buffer-window-list nil nil t))
      (when (and (< (window-start window) at) (eql (window-point window) (romacs-agent-log-foot-end)))
        (romacs-agent-log-foot--put-end window)))))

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
        (let ((ended (romacs-agent-log-foot--at-end (list window (car before)))))
          (when covered
            (unless romacs-agent-log-foot--overlay
              (setq romacs-agent-log-foot--overlay (make-overlay 1 1 nil t)))
            (overlay-put romacs-agent-log-foot--overlay 'window window)
            (overlay-put romacs-agent-log-foot--overlay 'display
                         `(space :width (1) :height ,(+ 0.5 (/ (float pixels) (frame-char-height))))))
          (romacs-agent-log-foot-place)
          (mapc #'romacs-agent-log-foot--put-end ended))))))

(provide 'romacs-agent-log-foot)
;;; romacs-agent-log-foot.el ends here
