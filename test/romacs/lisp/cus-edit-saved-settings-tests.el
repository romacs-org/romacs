;;; cus-edit-saved-settings-tests.el --- Nothing writes settings to a file -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Nothing reads or writes a settings file: cus-edit.el and novice.el.
;; The journey through a real session:
;; crates/romacs-vm-gui/harness/options_live.py.

(require 'ert)
(require 'cus-edit)
(require 'novice)

(defconst romacs-saved-settings-test--init ";; hand written\n(setq fill-column 72)\n")

(defun romacs-saved-settings-test--text (file)
  "FILE's text, or nil if it does not exist."
  (when (file-exists-p file)
    (with-temp-buffer (insert-file-contents file) (buffer-string))))

(defmacro romacs-saved-settings-test--with (spec &rest body)
  "Run BODY in a fresh directory with an init, bound as SPEC's (DIR INIT DEFAULT).
Saved buffers go with it; `custom-file' starts nil."
  (declare (indent 1))
  (let ((dir (nth 0 spec)) (init (nth 1 spec)) (default (nth 2 spec)))
    `(let* ((,dir (file-name-as-directory (make-temp-file "romacs-saved-settings" t)))
            (,init (expand-file-name "init.el" ,dir))
            (,default (expand-file-name "custom.el" ,dir))
            (user-emacs-directory ,dir)
            (user-init-file ,init)
            (custom-file nil)
            (init-file-had-error nil))
       (write-region romacs-saved-settings-test--init nil ,init nil 'silent)
       (unwind-protect (progn ,@body)
         (dolist (buffer (buffer-list))
           (when (string-prefix-p ,dir (or (buffer-file-name buffer) ""))
             (with-current-buffer buffer (set-buffer-modified-p nil))
             (kill-buffer buffer)))
         (delete-directory ,dir t)))))

(ert-deftest romacs-saved-settings-saving-writes-no-file ()
  ;; Each route GNU saves from: the value holds, and no file changes.
  (romacs-saved-settings-test--with (dir init default)
    (let ((custom-file default))
      (customize-save-variable 'kill-ring-max 123)
      (customize-push-and-save 'safe-local-variable-values '((romacs-saved-settings-test . 1)))
      (custom-save-all)
      (customize-save-customized)
      (disable-command 'forward-word)
      (should (eql kill-ring-max 123))
      (should (get 'kill-ring-max 'saved-value))
      (should (member '(romacs-saved-settings-test . 1) safe-local-variable-values))
      (should (eq (get 'forward-word 'disabled) t))
      (enable-command 'forward-word)
      (should-not (get 'forward-word 'disabled))
      (should (equal (romacs-saved-settings-test--text init) romacs-saved-settings-test--init))
      (should-not (file-exists-p default))
      (should-not (file-exists-p (expand-file-name ".emacs" dir))))))

(ert-deftest romacs-saved-settings-an-invalid-command-is-refused-without-a-file ()
  (romacs-saved-settings-test--with (dir init _default)
    (let ((user-init-file nil))
      (should-error (disable-command 'romacs-saved-settings-no-such))
      (should-not (get 'romacs-saved-settings-no-such 'disabled)))))

(ert-deftest romacs-saved-settings-no-file-is-read-at-startup ()
  "A session names no settings file and has nothing that loads one."
  (should-not custom-file)
  (should-not (fboundp 'romacs-saved-settings-start)))

;;; cus-edit-saved-settings-tests.el ends here
