;;; perf-org-native-test-support.el --- Compare Org nodes, for tests  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Read the same text with and without the native Org engine, as plain facts.

;;; Code:

(require 'org)
(require 'org-element)
(require 'org-romacs-engine)

(defconst perf-org-native--left-out
  '((:parent . "compared by identity, or by type and place at point")
    (:buffer . "names the buffer both read")
    (:granularity . "says how the tree was asked for")
    (:mode . "read by the element cache, which never holds native nodes")
    (:robust-begin . "read by the element cache")
    (:robust-end . "read by the element cache")
    (:cached . "set by the element cache")
    (:org-element--cache-sync-key . "set by the element cache"))
  "Properties a native node may lack, each with the reason.")

(defun perf-org-native--facts (node)
  "Return the type of NODE and every property but those left out.
A property with the value nil counts as absent, as it does for readers."
  (let ((secondary (org-element-property :secondary node)) facts)
    (org-element-properties-mapc
     (lambda (prop _value)
       (unless (assq prop perf-org-native--left-out)
         (when-let* ((value (org-element-property prop node)))
           (push (list prop
                       (cond ((stringp value) (substring-no-properties value))
                             ((and (consp value) (memq prop secondary))
                              (mapcar (lambda (object)
                                        (perf-org-native--tree-sig object node))
                                      value))
                             (t value)))
                 facts))))
     node)
    (cons (org-element-type node)
          (sort facts (lambda (a b) (string< (car a) (car b)))))))

(defun perf-org-native--elem-sig (el)
  "Return every property of Org element or object EL, and its ancestors' places."
  (when el
    (cons (perf-org-native--facts el)
          (mapcar (lambda (parent)
                    (list (org-element-type parent)
                          (org-element-begin parent)
                          (org-element-end parent)))
                  (org-element-lineage el)))))

(defun perf-org-native--scan-lines (text engine-on)
  "Collect `org-element-at-point' signatures for every line of TEXT with ENGINE-ON."
  (let ((org-romacs-native-engine engine-on)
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
        (inhibit-message t))
    (with-temp-buffer
      (insert text)
      (org-mode)
      (cons (perf-org-native--tree-sig (org-element-parse-buffer granularity))
            (not (eq (org-romacs-engine--parse-buffer granularity nil nil)
                     'fallback))))))

(provide 'perf-org-native-test-support)
;;; perf-org-native-test-support.el ends here
