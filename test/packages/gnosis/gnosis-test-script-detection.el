;;; gnosis-test-script-detection.el --- Script detection tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for script detection and input method mapping.
;; `gnosis-utils-detect-script' is pure -- no database needed.

;;; Code:

(require 'ert)
(require 'quail)

(require 'gnosis-utils)
(require 'gnosis)

;; ---- Group 1: gnosis-utils-detect-script ----

;; ---- Group 2: gnosis-script-input-method-alist lookup ----

;; ---- Group 3: gnosis--read-string-with-input-method ----
;; Use real Quail activation and restoration, stubbing only the input boundary.

(ert-deftest gnosis-test-read-string-cyrillic-input-method-active ()
  "Honor a custom Cyrillic mapping and inherit it during input."
  (with-temp-buffer
    (let ((gnosis-script-input-method-alist
           '((cyrillic . "cyrillic-translit"))))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (_prompt &optional _init _hist _default inherit)
                   (should inherit)
                   (should (equal current-input-method "cyrillic-translit"))
                   (should (eq input-method-function #'quail-input-method))
                   "typed answer")))
        (should (equal (gnosis--read-string-with-input-method "Answer: " "самолет")
                       "typed answer")))
      (should-not current-input-method))))

(ert-deftest gnosis-test-read-string-restores-real-input-method ()
  "Restore nil, same and different Quail methods after return, error or quit."
  (dolist (previous '(nil "greek" "cyrillic-translit"))
    (dolist (outcome '(return error quit))
      (ert-info ((format "Previous %S, outcome %S" previous outcome))
        (with-temp-buffer
          (activate-input-method previous)
          (let ((gnosis-script-input-method-alist '((greek . "greek")))
                result)
            (cl-letf (((symbol-function 'read-string)
                       (lambda (_prompt &optional _init _hist _default inherit)
                         (should inherit)
                         (should (equal current-input-method "greek"))
                         (should (eq input-method-function #'quail-input-method))
                         (if (eq outcome 'return) "typed answer"
                           (signal outcome '("Input interrupted"))))))
              (setq result
                    (condition-case err
                        (gnosis--read-string-with-input-method "Answer: " "α")
                      ((error quit) err))))
            (should (equal result (if (eq outcome 'return) "typed answer"
                                    (list outcome "Input interrupted"))))
            (should (equal current-input-method previous))
            (when previous
              (should (eq input-method-function #'quail-input-method)))))))))

(provide 'gnosis-test-script-detection)

;;; gnosis-test-script-detection.el ends here
