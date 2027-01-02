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

(provide 'romacs-fit-tests)
;;; romacs-fit-tests.el ends here
