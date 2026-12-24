;;; perf-org-native-properties-tests.el --- Native Org nodes hold what Lisp's hold  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Every property, of texts the native engine builds and of texts it must refuse.

;;; Code:

(require 'ert)
(require 'perf-org-native-test-support)

(defconst perf-org-native--built
  '("#+begin_src\nls (ref:one)\n#+end_src\n"
    "#+begin_src sh :tangle no\nls (ref:one)\n#+end_src\n"
    "#+begin_example\nls (ref:one)\n#+end_example\n"
    "#+begin_note :opt x\na *b*\n#+end_note\n"
    "#+begin_quote\na\n\nb\n#+end_quote\n"
    "x\\\\\n   y\n"
    "*x\\\\  \ny*\n"
    "| a\\\\ | [1/2] |\n")
  "Texts the native engine builds itself.")

(defconst perf-org-native--handed-over
  (append
   (mapcar (lambda (switches)
             (format "#+begin_src sh %s\nls (ref:one)\n#+end_src\n" switches))
           '("-r" "-k" "-n" "-n -r -k" "-r -k" "-i" "-n 10" "-n10" "+n5" "-nfoo"
             "-l \"(ref:%s)\""))
   (mapcar (lambda (switches)
             (format "#+begin_example %s\nls (ref:one)\n#+end_example\n" switches))
           '("-r" "-k" "-n10" "-n -r -k"))
   '("#+begin_src\tsh\nls\n#+end_src\n"
     "#+begin_src \tsh :exports results\nls\n#+end_src\n"
     "#+begin_quote\n\n#+end_quote\n"
     "#+begin_center\n\na\n#+end_center\n"
     "#+begin: foo\n\n#+end:\n"))
  "Texts the native engine must leave to the Lisp parser.")

(ert-deftest perf-org-native-block-and-object-parity ()
  "Blocks with and without switches, and line breaks, read as Lisp reads them."
  (pcase-dolist (`(,built . ,bodies) `((t . ,perf-org-native--built)
                                       (nil . ,perf-org-native--handed-over)))
    (dolist (body bodies)
      (let* ((text (concat "* A\n" body "after\n"))
             (native (perf-org-native--parse text 'object t)))
        (ert-info (body :prefix "text: ")
          (should (eq (cdr native) built))
          (should (equal (car native) (car (perf-org-native--parse text 'object nil))))
          (should (equal (perf-org-native--scan-lines text t)
                         (perf-org-native--scan-lines text nil)))
          (should (equal (perf-org-native--scan-context text t)
                         (perf-org-native--scan-context text nil))))))))

(ert-deftest perf-org-native-title-line-break-is-text ()
  "A headline title cannot hold a line break."
  (let ((native (perf-org-native--parse "* A x\\\\\nb\n" 'object t)))
    (should (cdr native))
    (should (equal (car native)
                   (car (perf-org-native--parse "* A x\\\\\nb\n" 'object nil))))))

(provide 'perf-org-native-properties-tests)
;;; perf-org-native-properties-tests.el ends here
