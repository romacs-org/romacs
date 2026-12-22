;;; romacs-agent-index-window-tests.el --- The windowed board against the full read -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Over random stores the board lists from the index's few rows what it
;; lists from every session.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-board)
(require 'romacs-agent-test-index)

(defun romacs-agent-index-window-tests--any (&rest values)
  "One of VALUES, by chance."
  (nth (random (length values)) values))

(defun romacs-agent-index-window-tests--random-store (root count)
  "Seed COUNT sessions of chance facts in ROOT, about a fifth of them loaded."
  (dotimes (n count)
    (let ((session (romacs-agent-test-index-seed
                    root n (romacs-agent-index-window-tests--any 'claude 'codex) 'idle
                    :status (romacs-agent-index-window-tests--any nil "idle" "idle" "ended" "unstarted" "ask")
                    :marker (romacs-agent-index-window-tests--any nil nil nil 'stopped 'cancelled)
                    ;; Few times, so that some are the same.
                    :at (+ 1700000000 (random 12))
                    :seen (romacs-agent-index-window-tests--any nil 0 4 6) :done (romacs-agent-index-window-tests--any 0 4 6)
                    :input 5 :settled (romacs-agent-index-window-tests--any nil nil -1 3 6)
                    :failed (zerop (random 8))
                    :parent (and (> n 2) (zerop (random 2))
                                 ;; Now and then one no store has.
                                 (romacs-agent-test-index-id (if (zerop (random 9)) 999 (random 3))))
                    :title (romacs-agent-index-window-tests--any "Fix parser" "fix ΚΌΣΜΟΣ" "κόσμος φωσφόρος" "ΦΩΣ parent:tips" "Other"))))
      ;; Its file may still say when it was to resume.
      (when (zerop (random 6)) (romacs-agent--manifest-put session "resumeAt" 1700009999.0))
      (when (zerop (random 5))
        (puthash (romacs-agent-id session) session romacs-agent--sessions)))))

(defun romacs-agent-index-window-tests--drawn (limit settled words)
  "The board's threads in the view of SETTLED and WORDS, reading LIMIT
unloaded roots, or with nil every session, as (ID KEY CHILDREN) each;
the number left out is the cdr."
  (with-temp-buffer
    (romacs-agent-board-mode)
    (let ((romacs-agent-board-window-limit limit) (romacs-agent-board--after-paint nil))
      (setq romacs-agent-board--settled settled romacs-agent-board--words words
            romacs-agent-board--history-stale nil)
      (romacs-agent-board--redraw t)
      (cons (cl-loop for row in (romacs-list-shown-rows)
                     when (eq (plist-get row :kind) 'thread)
                     collect (list (plist-get row :id) (plist-get row :key)
                                   ;; The plain active list reads no quiet child.
                                   (and (or settled words)
                                        (sort (copy-sequence (plist-get row :children)) #'string<))))
            (if limit (romacs-agent-board--read-more romacs-agent-board--unloaded) 0)))))

(defun romacs-agent-index-window-tests--page (full always limit)
  "FULL's rows a window of LIMIT shows: those of ALWAYS and the first LIMIT others."
  (cl-loop for row in full
           when (or (assoc (car row) always) (>= (cl-decf limit) 0)) collect row))

(ert-deftest romacs-agent-index-window-lists-what-the-full-read-does ()
  (dotimes (seed 24)
    (random (format "window-%s" seed))
    (romacs-agent-test-index-with-no-sqlite
      (let ((romacs-agent-history--listing nil))
        (romacs-agent-index-window-tests--random-store root 26)
        (dolist (settled '(nil t))
          (dolist (words `(nil ("fix") ("κόσμος") ("κόσμοσ") ("φωσ") ("φως") ("Parent:tips") ("FIX" "codex")
                               ,@(cl-loop for n below 3 collect
                                          (list (concat "parent:" (romacs-agent-test-index-id n))))))
            (ert-info ((format "seed %s, settled %s, words %S" seed settled words))
              (let ((full (car (romacs-agent-index-window-tests--drawn nil settled words)))
                    (always (car (romacs-agent-index-window-tests--drawn 0 settled words))))
                (should (equal (romacs-agent-index-window-tests--drawn 99 settled words) (cons full 0)))
                (dolist (limit '(1 3))
                  (let ((page (romacs-agent-index-window-tests--page full always limit)))
                    (should (equal (romacs-agent-index-window-tests--drawn limit settled words)
                                   (cons page (- (length full) (length page)))))))))))))))

(provide 'romacs-agent-index-window-tests)
;;; romacs-agent-index-window-tests.el ends here
