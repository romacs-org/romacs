;;; romacs-bundled-autoloads-tests.el --- What the runtime scan registers -*- lexical-binding: t; -*-
(require 'ert)
(require 'romacs-bundled-autoloads)

(defun romacs-bundled-autoloads-tests--prefixes (library)
  "The `register-definition-prefixes' forms the scan makes of LIBRARY."
  (let ((file (locate-library (concat library ".el") t)))
    (should file)
    (seq-filter (lambda (form) (eq (car-safe form) 'register-definition-prefixes))
                (romacs-bundled-autoloads--forms (file-name-directory file) (list file)))))

(ert-deftest romacs-bundled-autoloads-satisfy-package-dependencies ()
  "An extension can use the bundled versions without downloading or loading them."
  (require 'package)
  (let ((package-archive-contents nil)
        (requirements '((evil (1 15 0)) (goto-chg (1 7 5)))))
    (dolist (requirement requirements)
      (should (apply #'package-installed-p requirement)))
    (should-not (package-compute-transaction nil requirements))
    (should-not (package-installed-p 'evil '(2 0)))
    (should-not (assq 'evil-core package--builtin-versions))
    (should-not (featurep 'evil))
    (should-not (featurep 'goto-chg))))

(ert-deftest romacs-bundled-autoloads-batch-only-files-register-no-prefixes ()
  "Help's completion loads the files whose prefixes match what is typed: a
file only a batch run loads registers none; one a session has still does."
  (should-not (romacs-bundled-autoloads-tests--prefixes "romacs-ert-batch"))
  (should (romacs-bundled-autoloads-tests--prefixes "romacs-buffer-switch")))

;; Loading the viewers cost two thirds of a session's first file visit.
(ert-deftest romacs-bundled-autoloads-viewers-load-for-their-files-only ()
  "A visit asks each viewer about the file; one no viewer takes loads none."
  (let ((file (make-temp-file "visit" nil ".txt" "Text\n")))
    (unwind-protect
        (progn
          (should (memq 'documents-visit find-file-viewer-functions))
          (should (memq 'romacs-media-visit find-file-viewer-functions))
          (kill-buffer (find-file-noselect file))
          (should-not (featurep 'documents))
          (should-not (featurep 'romacs-media)))
      (delete-file file))))

;;; romacs-bundled-autoloads-tests.el ends here
