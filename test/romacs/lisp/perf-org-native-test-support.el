;;; perf-org-native-test-support.el --- Compare Org nodes, for tests  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Read the same text with and without the native Org engine, as plain facts.

;;; Code:

(require 'org)
(require 'org-element)
(require 'org-romacs-engine)

;; Every property is compared, with these two in terms both readings share:
;; `:parent' by identity in a tree and by the ancestors' facts at point, and
;; `:buffer' by whether it is the buffer read.  The element cache is off, as
;; Lisp notes its own state on the nodes in it.
(defun perf-org-native--fact (node property value)
  "Return VALUE of PROPERTY of NODE in terms both readings share."
  (cond ((bufferp value) (if (eq value (current-buffer)) 'this-buffer 'another))
        ((stringp value) (substring-no-properties value))
        ((and (consp value) (memq property (org-element-property :secondary node)))
         (mapcar (lambda (object) (perf-org-native--tree-sig object node)) value))
        (t value)))

(defun perf-org-native--facts (node)
  "Return the type of NODE and every property but its parent.
A property with the value nil counts as absent, as it does for readers."
  (let (facts)
    (org-element-properties-mapc
     (lambda (property _value)
       (unless (eq property :parent)
         (when-let* ((value (org-element-property property node)))
           (push (list property (perf-org-native--fact node property value)) facts))))
     node)
    (cons (org-element-type node)
          (sort facts (lambda (a b) (string< (car a) (car b)))))))

(defun perf-org-native--elem-sig (el)
  "Return every property of Org element or object EL and of its ancestors."
  (mapcar #'perf-org-native--facts (org-element-lineage el nil t)))

(defun perf-org-native--scan-lines (text engine-on)
  "Collect `org-element-at-point' signatures for every line of TEXT with ENGINE-ON."
  (let ((org-romacs-native-engine engine-on)
        (org-element-use-cache nil)
        (inhibit-message t)
        out)
    (with-temp-buffer
      (insert text)
      (org-mode)
      (goto-char (point-min))
      (while (not (eobp))
        (push (perf-org-native--elem-sig (org-element-at-point)) out)
        (forward-line 1))
      (push (perf-org-native--elem-sig (org-element-at-point (point-max))) out))
    (nreverse out)))

(defun perf-org-native--scan-context (text engine-on)
  "Collect `org-element-context' signatures at every char of TEXT with ENGINE-ON."
  (let ((org-romacs-native-engine engine-on)
        (org-element-use-cache nil)
        (inhibit-message t)
        out)
    (with-temp-buffer
      (insert text)
      (org-mode)
      (goto-char (point-min))
      (while (not (eobp))
        (push (cons (point) (perf-org-native--elem-sig (org-element-context))) out)
        (forward-char 1))
      (push (cons (point) (perf-org-native--elem-sig (org-element-context))) out))
    (nreverse out)))

(defun perf-org-native--tree-sig (node &optional parent)
  "Return every property of NODE and of all it holds.
Say too whether PARENT is the very node it names as its parent."
  (cons (eq (org-element-parent node) parent)
        (if (stringp node)
            (substring-no-properties node)
          (cons (perf-org-native--facts node)
                (mapcar (lambda (child) (perf-org-native--tree-sig child node))
                        (org-element-contents node))))))

(defun perf-org-native--parse (text granularity native)
  "Parse TEXT at GRANULARITY, with the NATIVE engine or without.
Return the facts of the tree, and whether the engine built it."
  (let ((org-romacs-native-engine native)
        (org-element-use-cache nil)
        (inhibit-message t))
    (with-temp-buffer
      (insert text)
      (org-mode)
      (cons (perf-org-native--tree-sig (org-element-parse-buffer granularity))
            (not (eq (org-romacs-engine--parse-buffer granularity nil nil)
                     'fallback))))))

(defun perf-org-native--standard-facts (granularity keep-deferred native)
  "Return the standard properties of each node of this buffer, none resolved.
Parse at GRANULARITY with KEEP-DEFERRED, by the NATIVE engine or without."
  (let* ((org-romacs-native-engine native)
         (org-element-use-cache nil)
         (tree (org-element-parse-buffer granularity nil keep-deferred)))
    (org-element-map tree org-element-all-elements
      (lambda (node)
        (cons (org-element-type node)
              (mapcar (lambda (property)
                        (list property
                              (perf-org-native--fact
                               node property (org-element-property-raw property node))))
                      (remq :parent org-element--standard-properties))))
      nil nil nil nil t)))

(provide 'perf-org-native-test-support)
;;; perf-org-native-test-support.el ends here
