;;; custom-tests.el --- Tests for custom.el: themes, comments and local options  -*- lexical-binding: t; -*-

;; Copyright (C) 2018-2026 Free Software Foundation, Inc.

;; This file is part of GNU Emacs.

;; GNU Emacs is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; GNU Emacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'cus-edit)

(ert-deftest custom-theme--load-path ()
  "Test `custom-theme--load-path' behavior."
  (ert-with-temp-directory temporary-file-directory :suffix "-custom"
    ;; Path is empty.
    (let ((custom-theme-load-path ()))
      (should (null (custom-theme--load-path))))

    ;; Path comprises non-existent file.
    (let* ((name (make-temp-name temporary-file-directory))
           (custom-theme-load-path (list name)))
      (should (not (file-exists-p name)))
      (should (null (custom-theme--load-path))))

    ;; Path comprises existing file.
    (ert-with-temp-file file :suffix "-custom"
      (let* ((custom-theme-load-path (list file)))
        (should (file-exists-p file))
        (should (not (file-directory-p file)))
        (should (null (custom-theme--load-path)))))

    ;; Path comprises existing directory.
    (ert-with-temp-directory dir :suffix "-custom"
      (let* ((custom-theme-load-path (list dir)))
        (should (file-directory-p dir))
        (should (equal (custom-theme--load-path) custom-theme-load-path))))

    ;; Expand `custom-theme-directory' path element.
    (let ((custom-theme-load-path '(custom-theme-directory)))
      (let ((custom-theme-directory (make-temp-name temporary-file-directory)))
        (should (not (file-exists-p custom-theme-directory)))
        (should (null (custom-theme--load-path))))
      (ert-with-temp-file custom-theme-directory :suffix "-custom"
        (should (file-exists-p custom-theme-directory))
        (should (not (file-directory-p custom-theme-directory)))
        (should (null (custom-theme--load-path))))
      (ert-with-temp-directory custom-theme-directory :suffix "-custom"
        (should (file-directory-p custom-theme-directory))
        (should (equal (custom-theme--load-path)
                       (list custom-theme-directory)))))

    ;; Expand t path element.
    (let ((custom-theme-load-path '(t)))
      (let ((data-directory (make-temp-name temporary-file-directory)))
        (should (not (file-exists-p data-directory)))
        (should (null (custom-theme--load-path))))
      (let ((data-directory temporary-file-directory)
            (themedir (expand-file-name "themes" temporary-file-directory)))
        (should (not (file-exists-p themedir)))
        (should (null (custom-theme--load-path)))
        (with-temp-file themedir)
        (should (file-exists-p themedir))
        (should (not (file-directory-p themedir)))
        (should (null (custom-theme--load-path)))
        (delete-file themedir)
        (make-directory themedir)
        (should (file-directory-p themedir))
        (should (equal (custom-theme--load-path) (list themedir)))))))

(ert-deftest custom-tests-require-theme ()
  "`require-theme' loads from the theme path and insists on the feature."
  (ert-with-temp-directory temporary-file-directory :suffix "-custom"
    (let* ((default-directory temporary-file-directory)
           (custom-theme-load-path (list default-directory))
           (load-path ()))
      (with-temp-file "custom-tests--a.el"
        (insert "(provide 'custom-tests--a)"))
      (make-empty-file "custom-tests--c.el")
      (should-not (featurep 'custom-tests--a))
      (should (eq (require-theme 'custom-tests--a) 'custom-tests--a))
      (delete-file "custom-tests--a.el")
      ;; Loaded once, it needs no file.
      (should (eq (require-theme 'custom-tests--a) 'custom-tests--a))
      (dolist (noerror '(nil t))
        (should-error (require-theme 'custom-tests--c noerror)))
      (should-error (require-theme 'custom-tests--e) :type 'file-missing)
      (should-not (require-theme 'custom-tests--e t))
      (should-not (featurep 'custom-tests--c)))))

(defcustom custom--test-user-option 'foo
  "User option for test."
  :group 'emacs
  :type 'symbol)

(defvar custom--test-variable 'foo
  "Variable for test.")

;; This is demonstrating bug#34027.
(ert-deftest custom--test-theme-variables ()
  "Test variables setting with enabling / disabling a custom theme."
  ;; We load custom-resources/custom--test-theme.el.
  (let ((custom-theme-load-path `(,(ert-resource-directory))))
    (load-theme 'custom--test 'no-confirm 'no-enable)
    ;; The variables have still their initial values.
    (should (equal custom--test-user-option 'foo))
    (should (equal custom--test-variable 'foo))

    (custom-set-variables
     '(custom--test-user-option 'baz)
     '(custom--test-variable 'baz))
    ;; The initial values have been changed.
    (should (equal custom--test-user-option 'baz))
    (should (equal custom--test-variable 'baz))

    ;; Enable and then disable.
    (enable-theme 'custom--test)
    (disable-theme 'custom--test)
    ;; The variables should have the changed values, by reverting.
    (should (equal custom--test-user-option 'baz))
    (should (equal custom--test-variable 'baz))))

(ert-deftest custom-test-enable-theme-keeps-settings ()
  "Test that enabling a theme doesn't change its settings."
  (let* ((custom-theme-load-path `(,(ert-resource-directory)))
         settings)
    (load-theme 'custom--test 'no-confirm 'no-enable)
    (setq settings (get 'custom--test 'theme-settings))
    (enable-theme 'custom--test)
    (should (equal settings (get 'custom--test 'theme-settings)))))

(defcustom custom--test-local-option 'initial
  "Buffer-local user option for testing."
  :group 'emacs
  :type '(choice (const initial) (const changed))
  :local t)

(defcustom custom--test-permanent-option 'initial
  "Permanently local user option for testing."
  :group 'emacs
  :type '(choice (const initial) (const changed))
  :local 'permanent)

(ert-deftest custom-test-local-option ()
  "Test :local user options."
  ;; Initial default values.
  (should (eq custom--test-local-option 'initial))
  (should (eq custom--test-permanent-option 'initial))
  (should (eq (default-value 'custom--test-local-option) 'initial))
  (should (eq (default-value 'custom--test-permanent-option) 'initial))
  (let ((obuf (current-buffer)))
    (with-temp-buffer
      ;; Changed buffer-local values.
      (setq custom--test-local-option 'changed)
      (setq custom--test-permanent-option 'changed)
      (should (eq custom--test-local-option 'changed))
      (should (eq custom--test-permanent-option 'changed))
      (should (eq (default-value 'custom--test-local-option) 'initial))
      (should (eq (default-value 'custom--test-permanent-option) 'initial))
      (with-current-buffer obuf
        (should (eq custom--test-local-option 'initial))
        (should (eq custom--test-permanent-option 'initial)))
      ;; Permanent variable remains unchanged.
      (kill-all-local-variables)
      (should (eq custom--test-local-option 'initial))
      (should (eq custom--test-permanent-option 'changed))
      (should (eq (default-value 'custom--test-local-option) 'initial))
      (should (eq (default-value 'custom--test-permanent-option) 'initial)))))

;; The three below set the option as a program does; GNU's own tests typed it
;; in a customize buffer.  A setting for this session alone is no saved value.
(defcustom custom--test-bug-21355-before 'foo
  "User option for `custom-test-no-saved-value-after-enabling-theme-2'."
  :type 'symbol :group 'emacs)

(defvar custom--test-bug-21355-after)

(ert-deftest custom-test-no-saved-value-after-enabling-theme ()
  "A theme with no setting for an option set by the user saves none."
  (let ((custom-theme-load-path `(,(ert-resource-directory))))
    (customize-set-variable 'mark-ring-max 160)
    (should-not (get 'mark-ring-max 'saved-value))
    (load-theme 'custom--test 'no-confirm)
    (disable-theme 'custom--test)
    (should (eq (caar (get 'mark-ring-max 'theme-value)) 'user))
    (should-not (get 'mark-ring-max 'saved-value))))

(ert-deftest custom-test-no-saved-value-after-enabling-theme-2 ()
  "A theme's setting for an option set by the user is not saved as theirs."
  (let ((custom-theme-load-path `(,(ert-resource-directory))))
    (customize-set-variable 'custom--test-bug-21355-before 'foobar)
    (should-not (get 'custom--test-bug-21355-before 'saved-value))
    (load-theme 'custom--test 'no-confirm 'no-enable)
    (enable-theme 'custom--test)
    (should (eq (caar (get 'custom--test-bug-21355-before 'theme-value)) 'user))
    (should-not (get 'custom--test-bug-21355-before 'saved-value))))

(ert-deftest custom-test-no-saved-value-after-customizing-option ()
  "A theme's value stashed for an option not yet defined is not saved."
  (let ((custom-theme-load-path `(,(ert-resource-directory))))
    (load-theme 'custom--test 'no-confirm 'no-enable)
    (enable-theme 'custom--test)
    (should-not (boundp 'custom--test-bug-21355-after))
    (should (eq (eval (car (get 'custom--test-bug-21355-after 'saved-value))) 'after))
    (defcustom custom--test-bug-21355-after 'initially "..."
      :type 'symbol :group 'emacs)
    (should (eq custom--test-bug-21355-after 'after))
    (customize-set-variable 'custom--test-bug-21355-after 'afterbar)
    (should (eq (caar (get 'custom--test-bug-21355-after 'theme-value)) 'user))
    (should-not (get 'custom--test-bug-21355-after 'saved-value))))

(defcustom custom-tests--:local-nil nil
  "Not local or permanent."
  :type 'number
  :group 'emacs)
(defcustom custom-tests--:local-t nil
  "Automatically local but not permanent."
  :type 'number
  :local t
  :group 'emacs)
(defcustom custom-tests--:local-permanent nil
  "Automatically local and permanent."
  :type 'number
  :local 'permanent
  :group 'emacs)
(defcustom custom-tests--:local-permanent-only nil
  "Permanent but not automatically local."
  :type 'number
  :local 'permanent-only
  :group 'emacs)
(ert-deftest custom-tests-defcustom-:local-keyword ()
  (should-not (local-variable-if-set-p 'custom-tests--:local-nil))
  (should-not (get 'custom-tests--:local-nil 'permanent-local))
  (should (local-variable-if-set-p 'custom-tests--:local-t))
  (should-not (get 'custom-tests--:local-t 'permanent-local))
  (should (local-variable-if-set-p 'custom-tests--:local-permanent))
  (should (get 'custom-tests--:local-permanent 'permanent-local))
  (should-not (local-variable-if-set-p 'custom-tests--:local-permanent-only))
  (should (get 'custom-tests--:local-permanent-only 'permanent-local)))

;;; custom-tests.el ends here
