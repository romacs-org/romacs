;;; romacs-fit-tests.el --- Shared piece-refit engine tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'romacs-fit)

(ert-deftest romacs-fit-merge-spans-pure ()
  "Overlapping or touching spans merge; disjoint spans order later-first."
  (should (equal (romacs-fit--merge-spans '(10 . 30) '(20 . 40)) '((10 . 40))))
  (should (equal (romacs-fit--merge-spans '(20 . 40) '(10 . 20)) '((10 . 40))))
  (should (equal (romacs-fit--merge-spans '(10 . 20) '(30 . 40)) '((30 . 40) (10 . 20))))
  (should (equal (romacs-fit--merge-spans '(30 . 40) '(10 . 20)) '((30 . 40) (10 . 20)))))

(defun romacs-fit-tests--insert-piece (label width)
  "Insert a refittable piece for LABEL formatted for WIDTH."
  (let* ((start (point))
         (text (format "%s:%d" label width)))
    (insert text)
    (put-text-property start (point) 'romacs-fit-tests-piece
                       (lambda (pos cols)
                         (let* ((end (next-single-property-change pos 'romacs-fit-tests-piece nil (point-max)))
                                (prop (get-text-property pos 'romacs-fit-tests-piece))
                                (replacement (format "%s:%d" label cols)))
                           (delete-region pos end)
                           (save-excursion
                             (goto-char pos)
                             (insert (propertize replacement 'romacs-fit-tests-piece prop)))
                           (+ pos (length replacement)))))))

(ert-deftest romacs-fit-pieces-visible-first-idle-end-and-unwatch ()
  "Visible pieces refit first, off-screen wait for idle, :end bounds work, unwatch cleans up."
  (let ((cols 80) (after-calls 0) (bound nil))
    (with-temp-buffer
      (romacs-fit-tests--insert-piece "top" 80)
      (insert "\n" (make-string 200 ?\n))
      (romacs-fit-tests--insert-piece "mid" 80)
      (insert "\n" (make-string 200 ?\n))
      (let ((tail-start (point)))
        (romacs-fit-tests--insert-piece "tail" 80)
        (setq bound (copy-marker tail-start t)))
      (romacs-fit-watch-pieces 'romacs-fit-tests-piece
                               :width (lambda () cols)
                               :end (lambda () bound)
                               :after (lambda () (setq after-calls (1+ after-calls))))
      (save-window-excursion
        (set-window-buffer (selected-window) (current-buffer))
        (set-window-start (selected-window) (point-min))
        (goto-char (point-min))
        (setq cols 40)
        (romacs-fit-pieces)
        (should (= after-calls 1))
        (should (= (romacs-fit-pieces-target) 40))
        ;; Visible top piece refitted immediately; off-screen mid waits for idle; tail is past :end.
        (should (string-search "top:40" (buffer-string)))
        (should (string-search "mid:80" (buffer-string)))
        (should (string-search "tail:80" (buffer-string)))
        (should (memq #'romacs-fit--pieces-before-redisplay pre-redisplay-functions))
        ;; Drain idle slices: mid refits, tail stays untouched past :end, hook clears.
        (while romacs-fit--pieces-next
          (let ((timer romacs-fit--pieces-timer))
            (cancel-timer timer)
            (romacs-fit--pieces-slice (current-buffer))))
        (should (string-search "mid:40" (buffer-string)))
        (should (string-search "tail:80" (buffer-string)))
        (should-not (memq #'romacs-fit--pieces-before-redisplay pre-redisplay-functions))
        ;; Same width does not refit or re-run :after; zoom runs :after once.
        (romacs-fit-pieces)
        (should (= after-calls 1))
        (romacs-fit--pieces-zoom)
        (should (= after-calls 2))
        ;; Unwatching cancels any pending pass and removes hooks.
        (setq cols 50)
        (romacs-fit-pieces)
        (let ((timer romacs-fit--pieces-timer))
          (romacs-fit-watch-pieces nil)
          (should-not (memq timer timer-idle-list))
          (should-not romacs-fit--pieces-next)
          (should-not (memq #'romacs-fit-pieces window-size-change-functions))
          (should-not (memq #'romacs-fit--pieces-before-redisplay pre-redisplay-functions)))))))

(ert-deftest romacs-fit-pieces-again-hidden-and-unready-end ()
  "Hidden `romacs-fit-pieces-again' fits synchronously; nil :end skips fitting."
  (let ((cols 60) (ready nil))
    (with-temp-buffer
      (romacs-fit-tests--insert-piece "only" 80)
      (romacs-fit-watch-pieces 'romacs-fit-tests-piece
                               :width (lambda () cols)
                               :end (lambda () (and ready (point-max))))
      (romacs-fit-pieces-again)
      (should (string-search "only:80" (buffer-string)))
      (setq ready t)
      (romacs-fit-pieces-again)
      (should (string-search "only:60" (buffer-string))))))

(defun romacs-fit-tests--drain ()
  "Drain all pending piece-refit idle slices in the current buffer."
  (let ((left 50))
    (while (and romacs-fit--pieces-next (> left 0))
      (setq left (1- left))
      (let ((timer romacs-fit--pieces-timer))
        (when timer (cancel-timer timer))
        (romacs-fit--pieces-slice (current-buffer))))
    (should-not romacs-fit--pieces-next)))

(defun romacs-fit-tests--insert-sized-piece (label width)
  "Insert a piece whose length changes with WIDTH (WIDTH chars after LABEL:)."
  (let* ((start (point))
         (format-piece (lambda (cols) (concat label ":" (make-string cols ?x)))))
    (insert (funcall format-piece width))
    (put-text-property start (point) 'romacs-fit-tests-piece
                       (lambda (pos cols)
                         (let* ((end (next-single-property-change pos 'romacs-fit-tests-piece nil (point-max)))
                                (prop (get-text-property pos 'romacs-fit-tests-piece))
                                (replacement (funcall format-piece cols)))
                           (delete-region pos end)
                           (save-excursion
                             (goto-char pos)
                             (insert (propertize replacement 'romacs-fit-tests-piece prop)))
                           (+ pos (length replacement)))))))

(ert-deftest romacs-fit-pieces-default-end-tracks-shrink-grow-and-narrow ()
  "Default :end follows shrinking/growing pieces and widens narrowed buffers."
  (let ((cols 80))
    (with-temp-buffer
      (insert "header\n" (make-string 200 ?\n))
      (romacs-fit-tests--insert-sized-piece "first" 80)
      (insert "\n")
      (romacs-fit-tests--insert-sized-piece "second" 80)
      (romacs-fit-watch-pieces 'romacs-fit-tests-piece :width (lambda () cols))
      (save-window-excursion
        (set-window-buffer (selected-window) (current-buffer))
        (set-window-start (selected-window) (point-min))
        (goto-char (point-min))
        ;; Shrink pieces dramatically while narrowed: must not signal args-out-of-range.
        (save-restriction
          (narrow-to-region (point-min) (+ (point-min) 7))
          (setq cols 5)
          (romacs-fit-pieces)
          (romacs-fit-tests--drain)
          (should (= (point-max) (+ (point-min) 7))))
        (should (string-search (concat "first:" (make-string 5 ?x) "\n") (buffer-string)))
        (should (string-search (concat "second:" (make-string 5 ?x)) (buffer-string)))
        (should-not (memq #'romacs-fit--pieces-before-redisplay pre-redisplay-functions))
        ;; Grow first piece past initial point-max: trailing second piece must still refit.
        (let ((initial-end (point-max)))
          (setq cols 120)
          (romacs-fit-pieces)
          (romacs-fit-tests--drain)
          (should (> (point-max) (+ initial-end 100)))
          (should (string-search (concat "first:" (make-string 120 ?x) "\n") (buffer-string)))
          (should (string-search (concat "second:" (make-string 120 ?x)) (buffer-string)))
          (should-not (memq #'romacs-fit--pieces-before-redisplay pre-redisplay-functions))))
      ;; Hidden narrowed `romacs-fit-pieces-again' refits outside narrowing and preserves it.
      (save-restriction
        (narrow-to-region (point-min) (+ (point-min) 7))
        (setq cols 12)
        (romacs-fit-pieces-again)
        (should (= (point-max) (+ (point-min) 7))))
      (should (string-search (concat "first:" (make-string 12 ?x) "\n") (buffer-string)))
      (should (string-search (concat "second:" (make-string 12 ?x)) (buffer-string))))))

(ert-deftest romacs-fit-pieces-reentrant-cancel-restart-and-reschedule ()
  "Callbacks cancelling or restarting mid-slice and repeat scheduling leak no timers."
  (let ((cols 80) (mode nil))
    (with-temp-buffer
      (insert "header\n" (make-string 200 ?\n))
      (let ((start (point)))
        (insert "trigger:80")
        (put-text-property start (point) 'romacs-fit-tests-piece
                           (lambda (pos width)
                             (pcase mode
                               ('cancel (romacs-fit-pieces-cancel) (+ pos 10))
                               ('restart (setq mode nil cols 25) (romacs-fit-pieces) (+ pos 10))
                               (_ (let ((end (next-single-property-change pos 'romacs-fit-tests-piece nil (point-max)))
                                        (prop (get-text-property pos 'romacs-fit-tests-piece))
                                        (replacement (format "trigger:%d" width)))
                                    (delete-region pos end)
                                    (save-excursion
                                      (goto-char pos)
                                      (insert (propertize replacement 'romacs-fit-tests-piece prop)))
                                    (+ pos (length replacement))))))))
      (insert "\n")
      (romacs-fit-tests--insert-piece "after" 80)
      (romacs-fit-watch-pieces 'romacs-fit-tests-piece :width (lambda () cols))
      ;; Scheduling twice cancels the prior timer.
      (romacs-fit--pieces-schedule)
      (let ((first romacs-fit--pieces-timer))
        (romacs-fit--pieces-schedule)
        (should-not (memq first timer-idle-list))
        (romacs-fit-pieces-cancel))
      (save-window-excursion
        (set-window-buffer (selected-window) (current-buffer))
        (set-window-start (selected-window) (point-min))
        (goto-char (point-min))
        ;; Cancel mid-slice leaves clean state and no timer.
        (setq mode 'cancel cols 40)
        (romacs-fit-pieces)
        (let ((timer romacs-fit--pieces-timer))
          (cancel-timer timer)
          (romacs-fit--pieces-slice (current-buffer))
          (should-not romacs-fit--pieces-next)
          (should-not romacs-fit--pieces-timer)
          (should-not (memq timer timer-idle-list))
          (should-not (memq #'romacs-fit--pieces-before-redisplay pre-redisplay-functions)))
        ;; Restart mid-slice keeps new pass's cursor/timer intact and drains cleanly at new width.
        (setq mode 'restart cols 50)
        (romacs-fit-pieces)
        (let ((old-timer romacs-fit--pieces-timer))
          (cancel-timer old-timer)
          (romacs-fit--pieces-slice (current-buffer))
          (should-not (memq old-timer timer-idle-list))
          (should romacs-fit--pieces-next)
          (should (= (romacs-fit-pieces-target) 25))
          (should (memq romacs-fit--pieces-timer timer-idle-list))
          (romacs-fit-tests--drain)
          (should (string-search "trigger:25" (buffer-string)))
          (should (string-search "after:25" (buffer-string)))
          (should-not romacs-fit--pieces-timer))))))

(ert-deftest romacs-fit-pieces-visible-reentrant-cancel-and-restart ()
  "Visible-span callbacks cancelling or restarting never resurrect a stale pass."
  (let ((cols 80) (mode nil) (after-calls 0))
    (with-temp-buffer
      (let ((start (point)))
        (insert "vis:80")
        (put-text-property start (point) 'romacs-fit-tests-piece
                           (lambda (pos width)
                             (pcase mode
                               ('stop (romacs-fit-watch-pieces nil) (+ pos 6))
                               ('restart (setq mode nil cols 25) (romacs-fit-pieces) (+ pos 6))
                               (_ (let ((end (next-single-property-change pos 'romacs-fit-tests-piece nil (point-max)))
                                        (prop (get-text-property pos 'romacs-fit-tests-piece))
                                        (replacement (format "vis:%d" width)))
                                    (delete-region pos end)
                                    (save-excursion
                                      (goto-char pos)
                                      (insert (propertize replacement 'romacs-fit-tests-piece prop)))
                                    (+ pos (length replacement))))))))
      (insert "\n" (make-string 200 ?\n))
      (romacs-fit-tests--insert-piece "off" 80)
      (save-window-excursion
        (set-window-buffer (selected-window) (current-buffer))
        (set-window-start (selected-window) (point-min))
        (goto-char (point-min))
        ;; Stopping watch from a visible fitter leaves no cursor, timer, hook or target.
        (romacs-fit-watch-pieces 'romacs-fit-tests-piece
                                 :width (lambda () cols)
                                 :after (lambda () (setq after-calls (1+ after-calls))))
        (setq mode 'stop cols 40)
        (romacs-fit-pieces)
        (should-not romacs-fit--pieces-spec)
        (should-not romacs-fit--pieces-next)
        (should-not romacs-fit--pieces-timer)
        (should-not (romacs-fit-pieces-target))
        (should-not (memq #'romacs-fit--pieces-before-redisplay pre-redisplay-functions))
        (should (= after-calls 0))
        ;; Restarting with a newer width from a visible fitter preserves the newer target.
        (romacs-fit-watch-pieces 'romacs-fit-tests-piece
                                 :width (lambda () cols)
                                 :after (lambda () (setq after-calls (1+ after-calls))))
        (setq mode 'restart cols 50)
        (romacs-fit-pieces)
        (should (= (romacs-fit-pieces-target) 25))
        (should (= after-calls 1))
        (romacs-fit-tests--drain)
        (should (string-search "vis:25" (buffer-string)))
        (should (string-search "off:25" (buffer-string)))
        (should-not romacs-fit--pieces-timer)))))

(provide 'romacs-fit-tests)
;;; romacs-fit-tests.el ends here
