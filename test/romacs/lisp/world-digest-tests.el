;;; world-digest-tests.el --- The world differential's digest  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)

(load (expand-file-name "../../../test/gnu/tools/world-digest.el"
                        (file-name-directory (or load-file-name buffer-file-name)))
      nil t)

(defun world-digest-test--timer (high low usecs psecs function args &optional idle)
  "A timer as timer.el makes it, due at HIGH LOW USECS PSECS; with IDLE,
an idle timer, whose time fields are that delay."
  (vector nil high low usecs nil function args idle psecs nil))

(ert-deftest world-digest-compares-a-timer-but-for-its-due-time ()
  (let ((now (world-digest-test--timer 1 2 3 4 'undo-auto--boundary-timer nil))
        (later (world-digest-test--timer 9 8 7 6 'undo-auto--boundary-timer nil))
        (other (world-digest-test--timer 1 2 3 4 'ignore nil))
        (text (lambda (value) (world-digest--text (world-digest--timeless value)))))
    ;; Due at another clock reading: the same state.
    (should (equal (funcall text now) (funcall text later)))
    (should (equal (funcall text (list now 'x)) (funcall text (list later 'x))))
    ;; Another callback, or a timer gone: another state.
    (should (not (equal (funcall text now) (funcall text other))))
    (should (not (equal (funcall text (list now)) (funcall text (list now later)))))
    (should (not (equal (funcall text (list now)) (funcall text nil))))
    ;; The timer itself is left alone.
    (should (eq (aref now 1) 1))
    ;; A vector of another shape is data, compared whole.
    (should (not (equal (funcall text [nil 1 2 3 nil f nil nil 4]) (funcall text [nil 9 2 3 nil f nil nil 4]))))))

(ert-deftest world-digest-compares-an-idle-timer-with-its-delay ()
  ;; timer-set-idle-time: an idle timer of 1 s and one of 60 s differ
  ;; in their time fields, which hold the delay.
  (let ((second (world-digest-test--timer 0 1 0 0 'jit-lock-stealth-fontify nil t))
        (minute (world-digest-test--timer 0 60 0 0 'jit-lock-stealth-fontify nil t))
        (text (lambda (value) (world-digest--text (world-digest--timeless value)))))
    (should (not (equal (funcall text second) (funcall text minute))))
    (should (not (equal (funcall text (list second)) (funcall text (list minute)))))
    (should (equal (funcall text (list second))
                   (funcall text (list (world-digest-test--timer 0 1 0 0 'jit-lock-stealth-fontify nil t)))))))

;;; world-digest-tests.el ends here
