;;; python-indent-region-tests.el --- Syntax properties around python-indent-region  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `python-indent-region' holds syntax properties still while it moves lines.
;; Text after the region must get them all the same.

;;; Code:

(require 'ert)
(require 'python)

(ert-deftest python-indent-region-leaves-later-strings-propertized ()
  "A string after the region that nothing propertized yet is still a string."
  (with-temp-buffer
    (insert "def f():\n  x = 1\n    y = 2\n" (make-string 40000 ?\n)
            "y = \"\"\"it's\nz\n\"\"\"\n")
    (let ((python-indent-guess-indent-offset nil)) (python-mode))
    (python-indent-region (point-min) 25)
    (goto-char (point-min))
    (should (search-forward "\n    x = 1\n    y = 2\n" nil t))
    (search-forward "\nz")
    (should (eq t (nth 3 (syntax-ppss))))))

(provide 'python-indent-region-tests)
;;; python-indent-region-tests.el ends here
