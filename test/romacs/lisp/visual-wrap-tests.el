;;; visual-wrap-tests.el --- Narrowed-buffer tests for visual-wrap -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'jit-lock)
(require 'visual-wrap)

(ert-deftest visual-wrap-narrowed-unsafe-display-terminates ()
  "Stop scanning unsafe display properties at narrowed `point-max'."
  (with-temp-buffer
    (insert (propertize "actual text" 'display "replacement"))
    (narrow-to-region 2 4)
    (should (equal (visual-wrap-prefix-function (point-min) (point-max))
                   '(jit-lock-bounds 2 . 4)))
    (should-not (get-text-property (point-min) 'wrap-prefix))
    (should (equal (get-text-property (point-min) 'display) "replacement"))))

(ert-deftest visual-wrap-narrowed-unsafe-display-via-mode ()
  "Enabling `visual-wrap-prefix-mode' in a narrowed display span does not hang."
  (with-temp-buffer
    (insert (propertize "actual text" 'display "replacement"))
    (narrow-to-region 2 4)
    (visual-wrap-prefix-mode 1)
    (unwind-protect
        (progn
          (jit-lock-fontify-now (point-min) (point-max))
          (should-not (get-text-property (point-min) 'wrap-prefix)))
      (visual-wrap-prefix-mode -1))))

(ert-deftest visual-wrap-narrowed-safe-line-before-unsafe-eob ()
  "Apply `wrap-prefix' to safe lines before an unsafe display span at narrowed EOB."
  (with-temp-buffer
    (insert "* hello\n")
    (insert (propertize "* world\n* more" 'display "replacement"))
    (narrow-to-region (point-min) 13)
    (visual-wrap-prefix-function (point-min) (point-max))
    (should (equal (get-text-property 1 'wrap-prefix)
                   `(space :align-to (+ (,(string-pixel-width "* " (current-buffer)))
                                        (0 . width)))))
    (should-not (get-text-property 9 'wrap-prefix))))

(ert-deftest visual-wrap-narrowed-unsafe-overlay-eob ()
  "Stop scanning when an unsafe overlay display property extends past narrowed EOB."
  (with-temp-buffer
    (insert "actual text")
    (let ((ov (make-overlay (point-min) (point-max))))
      (overlay-put ov 'display "replacement"))
    (narrow-to-region 2 4)
    (should (equal (visual-wrap-prefix-function (point-min) (point-max))
                   '(jit-lock-bounds 2 . 4)))
    (should-not (get-text-property (point-min) 'wrap-prefix))))

(provide 'visual-wrap-tests)
;;; visual-wrap-tests.el ends here
