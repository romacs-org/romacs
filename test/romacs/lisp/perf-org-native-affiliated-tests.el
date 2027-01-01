;;; perf-org-native-affiliated-tests.el --- Named Org code and results  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'perf-org-native-test-support)

(defun perf-org-native--affiliated-raw (node)
  "Keep explicit nils, missing keys and deferred offsets distinct in NODE."
  (let* ((props (cadr node))
         (slots (copy-sequence (plist-get props :standard-properties)))
         (parent (org-element-parent node)))
    (should (= (length slots) 18))
    (aset slots 17 (org-element-type parent))
    (list (car node) slots (copy-sequence (cddr props)))))

(defun perf-org-native--affiliated-point (native)
  "Read point with NATIVE or Lisp, including both ways to ask for context."
  (let* ((org-romacs-native-engine native)
         (node (if native (org-romacs-engine--at-point (point) nil)
                 (org-element-at-point))))
    (should-not (eq node 'fallback))
    (should (memq (car node) '(src-block fixed-width)))
    (should (eq (org-element-property :buffer node)
                (or (buffer-base-buffer) (current-buffer))))
    (should (eq (org-element-context node) node))
    (list (perf-org-native--affiliated-raw node)
          (perf-org-native--elem-sig node)
          (perf-org-native--elem-sig (org-element-context)))))

(defun perf-org-native--affiliated-positions (start end)
  "Compare every position from START through END, inclusively."
  (let ((org-element-use-cache nil))
    (cl-loop for pos from start to end do
             (goto-char pos)
             (ert-info ((format "%s at %s" (buffer-string) pos))
               (should (equal (perf-org-native--affiliated-point t)
                              (perf-org-native--affiliated-point nil)))))))

(defun perf-org-native--affiliated-tree (granularity keep native)
  "Check parent identity and keep raw leaves before resolving the tree."
  (let* ((org-romacs-native-engine native)
         (tree (if native (org-romacs-engine--parse-buffer granularity nil keep)
                 (org-element-parse-buffer granularity nil keep))))
    (should-not (eq tree 'fallback))
    (org-element-map tree t
      (lambda (parent)
        (dolist (child (org-element-contents parent))
          (should (eq (org-element-parent child) parent))))
      nil nil nil nil t)
    (list (org-element-map tree '(src-block fixed-width)
            #'perf-org-native--affiliated-raw nil nil nil nil t)
          (perf-org-native--tree-sig tree))))

(defun perf-org-native--affiliated-trees (repair)
  "Expect REPAIR holes only for cases requiring the Lisp parser."
  (let ((org-element-use-cache nil))
    (dolist (granularity '(greater-element element object))
      (let ((holes (cdr (romacs-org--parse-region
                         (point-min) (point-max) granularity
                         (org-romacs-engine--config)))))
        (should (eq (not (null holes)) repair)))
      (dolist (keep '(nil t))
        (should (equal (perf-org-native--affiliated-tree granularity keep t)
                       (perf-org-native--affiliated-tree granularity keep nil)))))))

(ert-deftest perf-org-native-affiliated-leaves ()
  "The keyword belongs to the leaf even when its value is empty."
  (dolist (text '("  #+nAmE: \tΒlock X \t\n#+begin_src sh :x λ  \nλ\n#+end_src\n \n\n"
                  "#+NAME:\n#+begin_src\n#+end_src"
                  "#+RESULTS: Name\n: α\n  :  β\n:\n\n"
                  "#+reSults[Λ7]: \tName  \n: x"
                  "#+RESULTS:\n: \n" "#+RESULTS[]:   \n: x\n"))
    (with-temp-buffer
      (insert "* Ω\n" text)
      (org-mode)
      (perf-org-native--affiliated-positions 5 (point-max))
      (perf-org-native--affiliated-trees nil))))

(ert-deftest perf-org-native-affiliated-containers ()
  "The item or drawer remains the parent of the affiliated leaves."
  (dolist (container '(("- item\n" . "- next\n") (":BOX:\n" . ":END:\n")))
    (with-temp-buffer
      (insert (car container))
      (let ((start (point)))
        (insert "  #+NAME: n\n  #+begin_src sh\n  x\n  #+end_src\n"
                "  #+RESULTS: n\n  : x\n")
        (let ((end (1- (point))))
          (insert (cdr container))
          (org-mode)
          (perf-org-native--affiliated-positions start end)
          (perf-org-native--affiliated-trees nil))))))

(defun perf-org-native--affiliated-bounds (native)
  "Read both leaf ends in a large section with NATIVE or Lisp."
  (let ((org-romacs-native-engine native)
        (org-element-use-cache nil))
    (goto-char (point-min))
    (mapcar (lambda (key)
              (search-forward key)
              (let ((node (if native (org-romacs-engine--at-point (point) nil)
                            (org-element-at-point))))
                (should-not (eq node 'fallback))
                (list (org-element-type node) (org-element-end node)
                      (org-element-property :post-blank node))))
            '("#+NAME:" "#+RESULTS:"))))

(ert-deftest perf-org-native-affiliated-large-section ()
  "The point window includes all blanks up to the next nonblank line."
  (with-temp-buffer
    (insert "* A\n#+NAME: n\n#+begin_src sh\nx\n#+end_src\n\n\n\n\n"
            "#+RESULTS: n\n: x\n\n\n\n\n\n  after\n" (make-string 70000 ?x))
    (org-mode)
    (should (equal (perf-org-native--affiliated-bounds t)
                   (perf-org-native--affiliated-bounds nil)))))

(ert-deftest perf-org-native-affiliated-unnamed-source ()
  "A native result must not change its unnamed sibling's raw properties."
  (with-temp-buffer
    (insert "#+begin_src sh\nx\n#+end_src\n#+RESULTS:\n: x\n")
    (org-mode)
    (let* ((org-romacs-native-engine t)
           (tree (org-element-parse-buffer 'element))
           (source (org-element-map tree 'src-block #'identity nil t)))
      (should source)
      (should-not (org-element-property :number-lines source 'missing)))
    (perf-org-native--affiliated-trees nil)))

(ert-deftest perf-org-native-affiliated-edits ()
  "Shift the text and edit the name through a narrowed indirect buffer."
  (with-temp-buffer
    (insert "* α\n* β\n#+begin_quote\n#+NAME: n\n#+begin_src sh\nδ\n#+end_src\n"
            "#+RESULTS[h]: n\n: 42\n#+end_quote\n")
    (org-mode)
    (perf-org-native--affiliated-trees nil)
    (goto-char (point-min))
    (insert "π\n")
    (let ((view (clone-indirect-buffer " *affiliated*" nil)))
      (unwind-protect
          (with-current-buffer view
            (goto-char (point-min))
            (search-forward "* β")
            (narrow-to-region (line-beginning-position) (point-max))
            (search-forward "#+NAME: ")
            (insert "Δ")
            (let ((start (line-beginning-position)))
              (search-forward "#+end_quote")
              (perf-org-native--affiliated-positions start (1- (line-beginning-position))))
            (perf-org-native--affiliated-trees nil))
        (kill-buffer view)))))

(ert-deftest perf-org-native-affiliated-repairs ()
  "An unsupported affiliation or element still needs Lisp, even beside a name."
  (let ((source "#+begin_src sh\nx\n#+end_src\n")
        (org-romacs-native-engine t)
        (org-element-use-cache nil))
    (dolist (text
             (append
              (mapcar (lambda (key) (concat "#+" key ": x\n" source))
                      '("DATA" "LABEL" "RESNAME" "SOURCE" "SRCNAME" "TBLNAME"
                        "HEADER" "HEADERS" "CAPTION" "ATTR_HTML" "RESULTS"
                        "NAME: a\n#+NAME" "NAME: a\n#+HEADER" "HEADER: x\n#+NAME"))
              '("#+RESULT: x\n: y\n" "#+NAME: x\n: y\n" "#+RESULTS: x\n#+RESULTS: y\n: z\n"
                "#+NAME: x\n#+begin_src sh\nx\n" "#+NAME: x\n#+begin_src sh -n\nx\n#+end_src\n"
                "#+NAME: x\n#+begin_example\nx\n#+end_example\n"
                "#+NAME: x\n#+begin_src\tsh\nx\n#+end_src\n"
                "#+NAME: n\n#+begin_src sh\f:x 1\nx\n#+end_src\n"
                "#+NAME: n\n#+begin_src a\u00a0b :x y\nx\n#+end_src\n"
                "#+NAME: x\n#+begin_src sh -n10\nx\n#+end_src\n"
                "#+NAME: x\n#+begin_src sh\n,* x\n#+end_src\n"
                "#+NAME: x\n[fn:1] a\n  b\n" "#+RESULTS: x\n| a |\n"
                "| a |\n#+tblfm: $1=2\n" "CLOCK: [2024-01-01 Mon 10:00]\n"
                "#+call: f()\n" "\\begin{eq}\nx\n\\end{eq}\n")))
      (ert-info (text)
        (with-temp-buffer
          (insert text)
          (org-mode)
          (should (eq (org-romacs-engine--at-point (point-min) nil) 'fallback))
          (perf-org-native--affiliated-trees t))))))

(ert-deftest perf-org-native-affiliated-orphans ()
  "A boundary keeps the keyword separate from the next element."
  (dolist (text '("#+NAME[a]: b\n#+begin_src sh\nx\n#+end_src\n"
                  "#+NAME: x\n\n#+begin_src sh\nx\n#+end_src\n"
                  "#+NAME: x\n# comment\n" "#+RESULTS: x\nCLOCK: [2024-01-01 Mon 10:00]\n"
                  "#+NAME: x\n* h\n" "#+begin_quote\n#+NAME: x\n#+end_quote\n"
                  "#+RESULTS: x"))
    (should (equal (perf-org-native--scan-lines text t)
                   (perf-org-native--scan-lines text nil)))
    (with-temp-buffer
      (insert text)
      (org-mode)
      (dolist (granularity '(greater-element element object))
        (should-not (perf-org-native--parse-difference granularity t))))))

(provide 'perf-org-native-affiliated-tests)
;;; perf-org-native-affiliated-tests.el ends here
