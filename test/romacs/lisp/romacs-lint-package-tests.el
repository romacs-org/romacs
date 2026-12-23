;;; romacs-lint-package-tests.el --- Check source-only package reviews -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'ert-x)
(require 'romacs-lint-package)

(defun romacs-lint-package-tests--output (status &rest files)
  "Review FILES, check STATUS and return the printed report."
  (with-output-to-string
    (should (= status (romacs-lint-package--review files)))))

(ert-deftest romacs-lint-package-catalog ()
  (ert-with-temp-file file :suffix ".el"
      :text "(require 'find-func) (require 'compile) (require 'term)"
    (should (string-search "[retired-term]" (romacs-lint-package-tests--output 0 file)))))

(ert-deftest romacs-lint-package-guidance ()
  (ert-with-temp-file file :suffix ".el"
      :text "(make-thread fn)\n(unknown-pkg-call)\n(make-thread fn)\n(unknown-pkg-call)"
    (let ((text (romacs-lint-package-tests--output 0 file)))
      (should (string-search (concat file ":1:") text))
      (should (string-search "make-thread" text))
      (should (string-search "isolate-spawn" text))
      (should (string-search "(also 3)" text))
      (should (string-search "undefined references without guidance 2" text))
      (should-not (string-search "unknown-pkg-call" text)))))

(defvar romacs-lint-package-tests--ran nil)

(ert-deftest romacs-lint-package-cross-file-data ()
  (ert-with-temp-directory dir :suffix "-review"
    (let ((default-directory dir)
          (romacs-lint-package-tests--ran nil))
      (with-temp-file "api.el"
        (insert "(setq romacs-lint-package-tests--ran t)\n"
                "(defun pkg-check-fn (x) x)\n"
                "(defmacro pkg-check-m (x) (setq romacs-lint-package-tests--ran t))"))
      (with-temp-file "caller.el"
        (insert "(pkg-check-m (car))\n(pkg-check-fn)"))
      (let ((text (romacs-lint-package-tests--output 1 "caller.el" "api.el")))
        (should (string-search "caller.el:2: error [arity] pkg-check-fn" text))
        (should (string-search "unexpanded macro uses 2" text))
        (should-not (string-search "[unexpanded]" text))
        (should-not (string-search "[arity] car" text))
        (should-not romacs-lint-package-tests--ran)
        (should-not (fboundp 'pkg-check-m))
        (should-not (get-file-buffer "caller.el"))))))

(ert-deftest romacs-lint-package-partial-input ()
  (ert-with-temp-file file :suffix ".el" :text "(car)\n("
    (let* ((missing (concat file ".missing"))
           (text (romacs-lint-package-tests--output 2 missing file)))
      (should (string-search (concat missing ":1: error [read]") text))
      (should (string-search (concat file ":2: error [read]") text))
      (should (string-search (concat file ":1: error [arity]") text))
      (should (string-search "read errors 2" text)))))

(ert-deftest romacs-lint-package-invalid-definition ()
  (ert-with-temp-file file :suffix ".el" :text "(defun pkg-invalid x nil)"
    (let ((text (romacs-lint-package-tests--output 1 file)))
      (should (string-search file text))
      (should (string-search "Expected (defun" text)))))

(provide 'romacs-lint-package-tests)
;;; romacs-lint-package-tests.el ends here
