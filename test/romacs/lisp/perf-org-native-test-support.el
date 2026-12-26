;;; perf-org-native-test-support.el --- Compare Org nodes, for tests  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Read the same text with and without the native Org engine, as plain facts.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'org-romacs-engine)

;; Every property is compared, with these two in terms both readings share:
;; `:parent' by identity in a tree and by the ancestors' facts at point, and
;; `:buffer' by whether it is the buffer read.  The element cache is off, as
;; Lisp notes its own state on the nodes in it.
(defvar perf-org-native--raw nil
  "Non-nil to take properties as they are, deferred ones unread.")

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
  (let ((facts (when perf-org-native--raw
                 ;; The walk below makes Lisp read `:deferred', which moves the bounds.
                 (list (cons :before-reading
                             (mapcar (lambda (property) (org-element-property-raw property node))
                                     '(:deferred :robust-begin :robust-end)))))))
    (org-element-properties-mapc
     (lambda (property value)
       (unless (eq property :parent)
         (when-let* ((value (if perf-org-native--raw
                                (unless (eq value 'org-element-ast--nil) value)
                              (org-element-property property node))))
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
Return the facts of the tree, and whether the engine built all of it."
  (let ((org-romacs-native-engine native)
        (org-element-use-cache nil)
        (inhibit-message t))
    (with-temp-buffer
      (insert text)
      (org-mode)
      (cons (perf-org-native--tree-sig (org-element-parse-buffer granularity))
            (null (cdr (romacs-org--parse-region (point-min) (point-max) granularity
                                                 (org-romacs-engine--config))))))))

(defun perf-org-native--deferred (tree)
  "Return each type and property of TREE whose value is still deferred."
  (let (left)
    (org-element-map tree t
      (lambda (node)
        (org-element-properties-mapc
         (lambda (property value)
           (when (org-element-deferred-p value)
             (push (cons (org-element-type node t) property) left)))
         node))
      nil nil nil t t)
    left))

(defun perf-org-native--list-identities (tree granularity)
  "Say of each list and item of TREE, in order, whose `:structure' it has.
Number the structures as they first appear.  Say too if an item's tag is
the very string in its row, as it is in a tree of GRANULARITY `element'."
  (let (seen)
    (org-element-map tree '(plain-list item)
      (lambda (node)
        (let* ((structure (org-element-property :structure node))
               (row (assq (org-element-begin node) structure)))
          (unless (memq structure seen)
            (setq seen (append seen (list structure))))
          (list (cl-position structure seen :test #'eq)
                (or (not (eq granularity 'element))
                    (eq (org-element-type node) 'plain-list)
                    (eq (org-element-property :tag node) (nth 5 row)))))))))

(defun perf-org-native--parse-difference (granularity keep-deferred)
  "Return what the engine and Lisp read differently in this buffer, or nil.
Both parse it at GRANULARITY with KEEP-DEFERRED.  With it both must defer
the same values, compared before any is read.  Without it neither may
leave a deferred value, whose buffer can be gone when it is read."
  (let* ((parse (lambda (native)
                  (let* ((org-romacs-native-engine native)
                         (tree (org-element-parse-buffer granularity nil keep-deferred)))
                    (list (if keep-deferred
                              (let ((perf-org-native--raw t)) (perf-org-native--tree-sig tree))
                            (perf-org-native--deferred tree))
                          (perf-org-native--list-identities tree granularity)
                          (perf-org-native--tree-sig tree)))))
         (native (funcall parse t))
         (lisp (funcall parse nil)))
    (unless (equal native lisp)
      (list granularity keep-deferred native lisp))))

(provide 'perf-org-native-test-support)
;;; perf-org-native-test-support.el ends here
