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
    "| a\\\\ | [1/2] |\n"
    "x\\\\\\\ny\n"
    "*a\nb\nc* http://a.bc, d\n"
    "x\n*\ny\n"
    "#+a:b: c\n"
    "#+begin: foo bar  \nx\n#+end:\n"
    "#+begin_quote\n#+end_quote\n"
    ":a%:\nx\n:end:\n"
    "ID: x, File: y\n")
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
     "#+begin: foo\n\n#+end:\n"
     "#+begin: x\n[fn:2] b\n#+end\n"
     "text\n#+caption[a [b]: c\ntext\n"
     "text\n\\begin{eq}\nx\n\\END{eq}\ntext\n"
     "- a\n  \\begin{eq}\nout\n  \\end{eq}\nmore\n"
     "[fn:1] a\n#+begin_quote\nx\n\n\n#+begin_src sh\n#+end_quote\n\n\nq\n#+end_src\n"
     "[[~/notes.org]] [[~][home]]\n"
     "[FN:a] b\n"
     "Http://a.bc/d <MAILTO:a@b.c> <File: x>\n"
     "#+begin_export html\n,* a\n#+end_export\n"
     "x [fn:a$] [fn:b'] [fn:c!] y\n"
     "*http://a.bc* \\foo{*b*} $a$ b\n"
     "a_\\foo *b*\n"
     ".[fn:[cite:@k]--src_sh[:a b]{ls}\n@@html:<]]b\n@@html:c@@ *d*\n"
     "{{{src_sh[:a b]{ls}\ncall_f({{{m(a)}}}) *d*\n"
     "{{{m(a}}} *b* c)}}} *d*\n"
     "][http://a.b:[fn::$>>] *c*\n"
     "#+caption[a] b]: c\n#+results[a[]: r\n\n"))
  "Texts that hold something only the Lisp parser reads right.")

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

(ert-deftest perf-org-native-entry-put-in-the-nodes-buffer ()
  "A property set through a node goes to the entry it was read from."
  (dolist (read (list #'org-element-at-point #'org-element-context
                      (lambda () (org-element-map (org-element-parse-buffer) 'bold #'identity nil t))))
    (with-temp-buffer
      (insert "* Source\nsome *bold* text\n")
      (org-mode)
      (search-backward "bold")
      (let ((node (let ((org-romacs-native-engine t)) (funcall read))))
        (with-temp-buffer
          (insert "* Other\ntext\n")
          (org-mode)
          (org-entry-put node "KEY" "value")
          (should (equal (buffer-string) "* Other\ntext\n")))
        (should (equal (org-entry-get (point-min) "KEY") "value"))))))

(ert-deftest perf-org-native-entry-put-after-the-indirect-buffer ()
  "A node read in an indirect buffer outlives it, as its text does."
  (with-temp-buffer
    (insert "* A\n*text*\n* B\nmore\n")
    (org-mode)
    (let* ((org-element-use-cache nil)
           (view (make-indirect-buffer (current-buffer) " *org-view*" t))
           (read (lambda (native)
                   (let ((org-romacs-native-engine native))
                     (with-current-buffer view
                       (goto-char 8)
                       (org-element-context)))))
           (node (funcall read t)))
      (with-current-buffer view
        (should (equal (perf-org-native--elem-sig node)
                       (perf-org-native--elem-sig (funcall read nil)))))
      (kill-buffer view)
      (org-entry-put (org-element-lineage node 'paragraph) "KEY" "value")
      (should (equal (org-entry-get 1 "KEY") "value")))))

(ert-deftest perf-org-native-heading-at-point-reads-on-demand ()
  "A heading's node finds what the entry gained after the node was read."
  (let ((org-element-use-cache nil))
    (dolist (native '(t nil))
      (with-temp-buffer
        (insert "* H\nabc\n")
        (org-mode)
        (let* ((org-romacs-native-engine native)
               (node (org-element-at-point 1)))
          (should (equal (list (org-element-property :robust-begin node)
                               (org-element-property :robust-end node))
                         '(7 9)))
          (org-entry-put 1 "KEY" "value")
          (goto-char 3)
          (insert "New ")
          (should (equal (org-element-property :raw-value node) "New H"))
          (should (equal (org-element-property :KEY node) "value")))))))

(ert-deftest perf-org-native-far-from-the-top ()
  "What stands far below the top of a long text knows how the text begins."
  (dolist (text (list (concat (make-string 5000 ?\n) "text\n")
                      (concat "* A\n" (make-string 300 ?\n) "** B")
                      (concat (mapconcat #'identity (make-list 7000 "some words\n\n\n")) "late\n")))
    (with-temp-buffer
      (insert text)
      (org-mode)
      (let* ((org-element-use-cache nil)
             (read (lambda (native)
                     (let ((org-romacs-native-engine native))
                       (perf-org-native--elem-sig (org-element-at-point (point-max)))))))
        (should (equal (funcall read t) (funcall read nil)))))))

(ert-deftest perf-org-native-refuses-other-syntax ()
  "The native engine leaves a buffer alone whose syntax settings are not the default."
  (with-temp-buffer
    (org-mode)
    (should (org-romacs-engine--active-p))
    (dolist (setting `((org-plain-list-ordered-item-terminator . ?.)
                       (org-list-allow-alphabetical . t)
                       (org-odd-levels-only . t)
                       (org-element-paragraph-separate
                        . ,(concat org-element-paragraph-separate "\\|^@STOP$"))
                       (org-element--object-regexp . "x")))
      (ert-info ((symbol-name (car setting)))
        (cl-progv (list (car setting)) (list (cdr setting))
          (should-not (org-romacs-engine--active-p)))))))

(provide 'perf-org-native-properties-tests)
;;; perf-org-native-properties-tests.el ends here
