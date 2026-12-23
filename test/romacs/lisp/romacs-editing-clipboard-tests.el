;;; romacs-editing-clipboard-tests.el --- Shared kill ring and interprogram clipboard -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(load "romacs-editing" nil t)

(defvar interprogram-paste-function nil)
(defvar interprogram-cut-function nil)

(ert-deftest clipboard-foreign-text-enters-empty-kill-ring ()
  (let ((kill-ring nil) (kill-ring-yank-pointer nil)
        (interprogram-paste-function (lambda () "Brave text λ\nsecond line"))
        (interprogram-cut-function (lambda (text) (error "Import must not re-export %s" text))))
    (should (equal (current-kill 0) "Brave text λ\nsecond line"))
    (should (equal kill-ring '("Brave text λ\nsecond line")))))

(ert-deftest clipboard-internal-copy-is-exported ()
  (let* ((kill-ring nil) (kill-ring-yank-pointer nil) (exported nil)
         (interprogram-paste-function nil)
         (interprogram-cut-function (lambda (text) (setq exported text))))
    (kill-new "Copied in Romacs λ")
    (should (equal exported "Copied in Romacs λ"))
    (should (equal (car kill-ring) exported))))

(ert-deftest clipboard-yank-pop-rotates-without-reading-desktop ()
  (let* ((kill-ring '("new" "old")) (reads 0)
         (kill-ring-yank-pointer nil)
         (interprogram-paste-function (lambda () (setq reads (1+ reads)) "foreign"))
         (interprogram-cut-function nil))
    (setq kill-ring-yank-pointer kill-ring)
    (should (equal (current-kill 1) "old"))
    (should (= reads 0))))

(ert-deftest clipboard-empty-ring-has-a-useful-error ()
  (let ((kill-ring nil) (kill-ring-yank-pointer nil)
        (interprogram-paste-function nil))
    (should
     (equal (condition-case condition (current-kill 0)
              (error (error-message-string condition)))
            "Kill ring is empty"))))

(ert-deftest clipboard-failure-preserves-internal-copy-and-yank ()
  (with-temp-buffer
    (let ((read-function (symbol-function 'romacs--clipboard-text))
          (write-function (symbol-function 'romacs--clipboard-set))
          (kill-ring nil) (kill-ring-yank-pointer nil)
          (romacs-clipboard-last-text "previous clipboard")
          (interprogram-cut-function 'romacs-clipboard-select-text)
          (interprogram-paste-function 'romacs-clipboard-selection-value))
      (unwind-protect
          (progn
            (fset 'romacs--clipboard-text (lambda () (error "Fixture clipboard timeout")))
            (fset 'romacs--clipboard-set (lambda (_) (error "Fixture clipboard unavailable")))
            (kill-new "Internal copy λ")
            (should (equal (car kill-ring) "Internal copy λ"))
            (should (equal romacs-clipboard-last-text "previous clipboard"))
            (call-interactively 'yank)
            (should (equal (buffer-string) "Internal copy λ"))
            (should (equal romacs-clipboard-last-text "previous clipboard")))
        (fset 'romacs--clipboard-text read-function)
        (fset 'romacs--clipboard-set write-function)))))

;;; romacs-editing-clipboard-tests.el ends here
