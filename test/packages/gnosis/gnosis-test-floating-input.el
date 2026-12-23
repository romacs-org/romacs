;;; gnosis-test-floating-input.el --- Floating input integration for Gnosis -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verify that Gnosis encounter answer prompts delegate to
;; `romacs-input-read-string' with the study window and script input-method,
;; keep answers out of history, and that the header stays readable.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'gnosis)
(require 'gnosis-review)
(require 'romacs-input)

(defvar romacs-complete-position)

(ert-deftest gnosis-test-floating-input-passes-study-window-and-script-method ()
  "Answer prompts read at the study window's bottom, without a history.
A Greek answer selects the Greek input method; a Latin name selects none."
  (let ((gnosis-script-input-method-alist '((greek . "greek")))
        (romacs-complete-position 'top)
        (win (selected-window)))
    (save-window-excursion
      (with-temp-buffer
        (set-window-buffer win (current-buffer))
        (pcase-dolist (`(,prompt ,answer ,method) '(("Answer: " "Αθήνα" "greek")
                                                    ("Name: " "femur" nil)))
          (cl-letf (((symbol-function 'romacs-input-read-string)
                     (lambda (seen &rest args)
                       (should (equal prompt seen))
                       (should (eq romacs-complete-position 'bottom))
                       (should (equal method (plist-get args :input-method)))
                       (should (eq t (plist-get args :history)))
                       (should (eq win (plist-get args :window)))
                       "typed")))
            (should (equal "typed" (gnosis--read-string-with-input-method prompt answer)))))
        (should (eq romacs-complete-position 'top))))))

(ert-deftest gnosis-test-header-total-clears-contrast-under-inactive-pane-dim ()
  "Derived `gnosis-face-header-total' clears 4.5:1 on active and dimmed panes.
On a mid gray only a dark total does.  Changing `romacs-pane-dim' derives anew."
  (pcase-dolist (`(,shadow ,active ,inactive ,frame)
                 '(("#9ca0b0" "#e6e9ef" "#dce0e8" "#eff1f5")
                   ("#888888" "#b0b0b0" "#b0b0b0" "#b0b0b0")))
    (ert-info (active)
      (let ((total (gnosis-review--header-total-color shadow active inactive frame 0.12)))
        (should (>= (romacs-color-contrast total active) 4.5))
        (should (>= (romacs-color-contrast (gnosis-review--blend-linear total frame 0.12)
                                           (gnosis-review--blend-linear inactive frame 0.12))
                    4.5)))))
  (let ((saved-dim romacs-pane-dim)
        (saved-last romacs-chrome--last-dim)
        (saved (mapcar (lambda (face) (cons face (get face 'face-defface-spec)))
                       '(gnosis-face-header-total gnosis-face-header-count)))
        (total (lambda ()
                 (plist-get (cdar (get 'gnosis-face-header-total 'face-defface-spec))
                            :foreground))))
    (unwind-protect
        (cl-letf (((symbol-function 'face-foreground)
                   (lambda (face &rest _) (pcase face ('default "#4c4f69") ('shadow "#9ca0b0"))))
                  ((symbol-function 'face-background)
                   (lambda (face &rest _) (pcase face ('default "#eff1f5") (_ "#e6e9ef")))))
          (customize-set-variable 'romacs-pane-dim 0.12)
          (let ((at-12 (funcall total)))
            (customize-set-variable 'romacs-pane-dim 0.15)
            (should-not (equal at-12 (funcall total)))
            (should (>= (romacs-color-contrast
                         (gnosis-review--blend-linear (funcall total) "#eff1f5" 0.15)
                         (gnosis-review--blend-linear "#e6e9ef" "#eff1f5" 0.15))
                        4.5))))
      (setq romacs-pane-dim saved-dim
            romacs-chrome--last-dim saved-last)
      (pcase-dolist (`(,face . ,spec) saved)
        (when spec (face-spec-set face spec 'face-defface-spec))))))

(provide 'gnosis-test-floating-input)
;;; gnosis-test-floating-input.el ends here
