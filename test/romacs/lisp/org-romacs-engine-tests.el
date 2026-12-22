;;; org-romacs-engine-tests.el --- Native Org element lookup  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'org-element)

(ert-deftest org-romacs-engine-element-and-context-at-point ()
  "Look up a headline and an inline object in a fresh Org buffer."
  (with-temp-buffer
    (insert "* Heading\nParagraph with ~code~.\n")
    (org-mode)
    (should (org-romacs-engine--active-p))
    (goto-char (point-min))
    (let ((headline (org-element-at-point)))
      (should (eq (org-element-type headline) 'headline))
      (should (equal (org-element-property :raw-value headline) "Heading")))
    (search-forward "~co")
    (let ((object (org-element-context)))
      (should (eq (org-element-type object) 'code))
      (should (equal (org-element-property :value object) "code")))))

;; GNU's default `org-list-allow-alphabetical' is nil, so "C. A. Webber"
;; at the start of a line continues the paragraph (real ORG-NEWS text).
(defconst org-romacs-engine-tests--alpha-text
  "* H\n\n     Thanks to\n     C. A. Webber for a patch to this effect.\n\n* N\n")

(ert-deftest org-romacs-engine-alpha-bullet-continues-paragraph ()
  "A single-letter bullet line does not end a paragraph by default."
  (with-temp-buffer
    (insert org-romacs-engine-tests--alpha-text)
    (org-mode)
    (should (org-romacs-engine--active-p))
    (goto-char (point-min))
    (search-forward "Thanks")
    (let ((paragraph (org-element-at-point)))
      (should (eq (org-element-type paragraph) 'paragraph))
      (should (= (org-element-property :end paragraph)
                 (progn (search-forward "effect.\n\n") (point)))))
    (search-backward "Thanks")
    (org-fill-paragraph)
    (should (equal (buffer-string)
                   "* H\n\n     Thanks to C. A. Webber for a patch to this effect.\n\n* N\n"))))

(ert-deftest org-romacs-engine-alpha-bullet-inside-item ()
  "A single-letter bullet line stays inside a numeric item by default."
  (with-temp-buffer
    (insert "1. first\n   b. same item\n2. second\n")
    (org-mode)
    (goto-char (point-min))
    (search-forward "same")
    (let ((item (org-element-lineage (org-element-at-point) '(item) t)))
      (should (equal (org-element-property :bullet item) "1. "))
      (should (= (org-element-property :end item)
                 (progn (search-forward "\n") (point)))))))

(ert-deftest org-romacs-engine-alpha-bullets-allowed ()
  "With alphabetical bullets allowed, Org falls back to GNU parsing."
  (let ((org-list-allow-alphabetical t))
    (with-temp-buffer
      (insert "* H\na. one\nb. two\n")
      (org-mode)
      (should-not (org-romacs-engine--active-p))
      (goto-char (point-min))
      (search-forward "two")
      (let ((item (org-element-lineage (org-element-at-point) '(item) t)))
        (should (equal (org-element-property :bullet item) "b. "))))))

;; Drawers GNU's `org-element-org-data-parser' reads as the document's own.
(defconst org-romacs-engine-tests--file-drawers
  '(":PROPERTIES:\n:ID: root\n:CATEGORY: notes\n:FOO: a\n:FOO+: b\n:END:\n"
    "# comment\n\n:PROPERTIES:\n:ID: root\n:header-args: :tangle no\n:END:\n#+CATEGORY: k\n"
    "\n\n:PROPERTIES:\n:ID: r\u00e9\u4e2d\n:END:\n"
    ":PROPERTIES:\n:END:\n")
  "File property drawers, each opening a document.")

(defconst org-romacs-engine-tests--drawer-body
  "Intro *bold* text.\n\n| a | b |\n\n* One :t:\n:PROPERTIES:\n:ID: one\n:END:\nBody.\n** Two\nEnd ~code~.\n"
  "What follows a file property drawer.")

(defun org-romacs-engine-tests--facts (node)
  "NODE and its ancestors: types, places and what they inherit."
  (append
   (mapcar (lambda (el)
             (cons (org-element-type el)
                   (mapcar (lambda (prop) (org-element-property prop el))
                           '(:begin :end :contents-begin :contents-end :post-blank :ID :CATEGORY :FOO))))
           (org-element-lineage node nil t))
   (mapcar (lambda (prop) (org-element-property-inherited prop node 'with-self))
           '(:ID :CATEGORY :HEADER-ARGS :FOO))))

(defun org-romacs-engine-tests--walk (native text)
  "Facts at each position of TEXT, read by the NATIVE engine or by Lisp.
The native reads leave Lisp's element cache empty; Lisp reads without it."
  (with-temp-buffer
    (insert text)
    (org-mode)
    (unless native (setq-local org-element-use-cache nil))
    (cl-letf (((symbol-function 'org-romacs-engine--active-p) (lambda () native)))
      (prog1
          (cl-loop for pos from (point-min) to (point-max)
                   collect (progn (goto-char pos)
                                  (list pos
                                        (org-romacs-engine-tests--facts (org-element-at-point))
                                        (org-element-type (org-element-context)))))
        (when native
          (should-not (eq (org-romacs-engine--at-point (point-max) nil) 'fallback)))))))

(ert-deftest org-romacs-engine-file-drawer-reads-as-lisp ()
  "A file property drawer keeps the native engine, and every answer."
  (dolist (drawer org-romacs-engine-tests--file-drawers)
    (let ((text (concat drawer org-romacs-engine-tests--drawer-body)))
      (cl-mapc (lambda (native lisp) (should (equal native lisp)))
               (org-romacs-engine-tests--walk t text)
               (org-romacs-engine-tests--walk nil text)))))

(ert-deftest org-romacs-engine-file-drawer-parses-as-lisp ()
  "A document with a file property drawer parses to the same tree, whole
and narrowed to a subtree."
  (dolist (drawer org-romacs-engine-tests--file-drawers)
    (dolist (narrow '(nil t))
      (cl-flet ((tree (native)
                  (with-temp-buffer
                    (insert drawer org-romacs-engine-tests--drawer-body)
                    (org-mode)
                    (when narrow
                      (search-backward "* One")
                      (org-narrow-to-subtree))
                    (cl-letf (((symbol-function 'org-romacs-engine--active-p) (lambda () native)))
                      (when native
                        (should-not (eq (org-romacs-engine--parse-buffer 'object nil nil) 'fallback)))
                      (let ((parsed (org-element-parse-buffer)))
                        (cons (org-element-interpret-data parsed)
                              (org-element-map parsed org-element-all-elements
                                #'org-romacs-engine-tests--facts nil nil nil t)))))))
        (should (equal (tree t) (tree nil)))))))

(provide 'org-romacs-engine-tests)
;;; org-romacs-engine-tests.el ends here
