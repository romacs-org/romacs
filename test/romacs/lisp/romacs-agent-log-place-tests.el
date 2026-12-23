;;; romacs-agent-log-place-tests.el --- A chat drawn afresh keeps its reader's place -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-log)

(defun romacs-agent-log-place-tests--line (pos)
  "The text of the line at POS."
  (save-excursion (goto-char pos) (buffer-substring-no-properties (pos-bol) (pos-eol))))

(defun romacs-agent-log-place-tests--redrawn (place scrolled &optional tail)
  "In a chat of two earlier pages, call PLACE with its window, SCROLLED up
or at the end, and draw afresh the tail alone, or TAIL's lines.  Return the
line the window starts at, that of its point, or how far before the draft
that is below the transcript, and the number of lines above the window."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (romacs-agent-log-mode)
      (let ((session (romacs-agent--make :id "s-place" :harness 'claude :state 'idle))
            (lines '("ready" "unique" "ready" "after" "ready" "last")))
        (setq romacs-agent-log--session session romacs-agent-log--floating nil
              romacs-agent-log--end (copy-marker (point-min) t)
              romacs-agent-log--input (point-min-marker))
        (romacs-agent-log--separator t)
        (cl-flet ((said (lines)
                    (dolist (line lines) (romacs-agent-log--put (concat line "\n")))))
          (said lines)
          (romacs-agent-log--draw-above session 'transcript (lambda () (said '("early 3" "early 4"))))
          (romacs-agent-log--draw-above session nil (lambda () (said '("early 1" "early 2"))))
          (funcall place (selected-window))
          ;; Batch lays nothing out: say what the window shows.
          (cl-letf (((symbol-function 'window-end)
                     (lambda (&rest _) (if scrolled (1+ (window-start)) (point-max)))))
            (romacs-agent-log--redraw (lambda () (said (or tail lines)))))
          (list (romacs-agent-log-place-tests--line (window-start))
                (if (< (window-point) romacs-agent-log--end) (romacs-agent-log-place-tests--line (window-point))
                  (- romacs-agent-log--input (window-point)))
                (count-lines (point-min) (window-start))))))))

(defun romacs-agent-log-place-tests--at (text &optional nth)
  "A function that starts a window at the NTH line of TEXT, its point there."
  (lambda (window)
    (goto-char (point-min))
    (re-search-forward (concat "^" text "$") nil nil (or nth 1))
    (set-window-start window (pos-bol) t)
    (set-window-point window (pos-bol))))

(ert-deftest romacs-agent-log-place-redraw-keeps-a-scrolled-up-line ()
  (should (equal (romacs-agent-log-place-tests--redrawn (romacs-agent-log-place-tests--at "unique") t)
                 '("unique" "unique" 1)))
  ;; The second of three that say the same.
  (should (equal (romacs-agent-log-place-tests--redrawn (romacs-agent-log-place-tests--at "ready" 2) t)
                 '("ready" "ready" 2))))

(ert-deftest romacs-agent-log-place-redraw-without-the-line-shows-what-followed ()
  "A page drawn no more was above all that is: its reader is at the top."
  (should (equal (romacs-agent-log-place-tests--redrawn (romacs-agent-log-place-tests--at "early 2") t)
                 '("ready" "ready" 0)))
  ;; Its point's line alone gone.
  (should (equal (romacs-agent-log-place-tests--redrawn
                  (lambda (window)
                    (funcall (romacs-agent-log-place-tests--at "unique") window)
                    (search-forward "after")
                    (set-window-point window (point)))
                  t '("ready" "unique" "ready" "last"))
                 '("unique" "unique" 1))))

(ert-deftest romacs-agent-log-place-redraw-keeps-a-point-below-the-transcript ()
  "A point on the chat's chrome or in its composer stays by the composer."
  (dolist (back '(0 1))
    (should (equal back (nth 1 (romacs-agent-log-place-tests--redrawn
                                (lambda (window) (set-window-point window (- romacs-agent-log--input back)))
                                nil))))))

(provide 'romacs-agent-log-place-tests)
;;; romacs-agent-log-place-tests.el ends here
