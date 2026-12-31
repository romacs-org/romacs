;;; romacs-editing-clipboard-tests.el --- Shared kill ring and interprogram clipboard -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'replace)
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

(ert-deftest clipboard-append-preserves-intervening-copy ()
  (with-temp-buffer
    (let* ((kill-ring (list "A" "older"))
           (kill-ring-yank-pointer kill-ring)
           (last-command nil)
           (kill-do-not-save-duplicates t)
           (save-interprogram-paste-before-kill t)
           (interprogram-paste-function (lambda () "external"))
           (interprogram-cut-function nil))
      (insert "B\n")
      (goto-char (point-min))
      (append-next-kill)
      (kill-line)
      (should (equal kill-ring '("AB" "external" "older"))))))

(ert-deftest clipboard-yank-during-a-kills-import-finds-that-kill ()
  "The next key runs while a kill waits for the clipboard it saves."
  (let* ((kill-ring (list "previous")) (kill-ring-yank-pointer kill-ring)
         (kill-ring-max 3) (yanked nil)
         (save-interprogram-paste-before-kill t)
         (interprogram-cut-function nil)
         (interprogram-paste-function
          (lambda ()
            (let ((interprogram-paste-function nil)) (push (current-kill 0) yanked))
            "external")))
    (kill-new "first")
    (kill-new "second")
    (should (equal yanked '("second" "first")))
    (should (equal kill-ring '("second" "external" "first")))))

(ert-deftest clipboard-a-kill-that-waited-leaves-a-newer-one-published ()
  (dolist (append '(nil t))
    (let* ((kill-ring nil) (kill-ring-yank-pointer nil) (published nil)
           (save-interprogram-paste-before-kill t)
           (interprogram-cut-function (lambda (text) (push text published)))
           (interprogram-paste-function
            (lambda ()
              (let ((interprogram-paste-function nil))
                (if append (kill-append "+newer" nil) (kill-new "newer")))
              nil)))
      (kill-new "older")
      (should (equal published (list (car kill-ring)))))))

(ert-deftest clipboard-text-read-across-a-kill-is-older-than-it ()
  (let ((read-function (symbol-function 'romacs--clipboard-text))
        (write-function (symbol-function 'romacs--clipboard-set))
        (romacs-clipboard-last-text nil))
    (unwind-protect
        (progn
          (fset 'romacs--clipboard-set #'ignore)
          (fset 'romacs--clipboard-text
                (lambda () (romacs-clipboard-select-text "kill") "external"))
          (should-not (romacs-clipboard-selection-value))
          (should (equal romacs-clipboard-last-text "kill")))
      (fset 'romacs--clipboard-text read-function)
      (fset 'romacs--clipboard-set write-function))))

(ert-deftest clipboard-quit-during-import-still-finishes-kill ()
  (dolist (bulk '(t nil))
    (with-temp-buffer
      (let* ((kill-ring nil) (kill-ring-yank-pointer nil)
             (last-command nil) (published nil) (reads 0)
             (save-interprogram-paste-before-kill t)
             (interprogram-paste-function
              (lambda ()
                (setq reads (1+ reads))
                (when (= reads 3) (signal 'quit nil))))
             (interprogram-cut-function (lambda (text) (setq published text))))
        (insert "a\nb\nc\nd\n")
        (goto-char (point-min))
        (should (eq (condition-case nil
                        (if bulk (kill-matching-lines ".")
                          (while (not (eobp))
                            (kill-region (point) (line-beginning-position 2))))
                      (quit 'stopped))
                    'stopped))
        (should (equal (buffer-string) "d\n"))
        (should (equal (car kill-ring) (if bulk "a\nb\nc\n" "c\n")))
        (should (equal published (car kill-ring)))))))

;;; romacs-editing-clipboard-tests.el ends here
