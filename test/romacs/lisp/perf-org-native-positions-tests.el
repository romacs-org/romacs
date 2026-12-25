;;; perf-org-native-positions-tests.el --- Native Org elements begin and end where Lisp's do  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Lines that look like the start of an element and are not, and lines whose
;; reading the native engine leaves to Lisp along with their whole section.

;;; Code:

(require 'ert)
(require 'perf-org-native-test-support)

(defconst perf-org-native--repaired
  '("text\n:drw:\nmore\n" "text\n#+begin_src sh\nmore\n" "text\n\\begin{a}\nmore\n"
    "text\n:drw:\nz\n:end:\n" "text\n#+begin_src sh\nx\n#+end_src\n"
    ":end:\n:end:\n" ":end:\ntext\n:end:\n" ":drw:\nz\n:end:\n:end:\n"
    "#+label: m\nz\n" "#+result: m\nz\n" "#+srcname: m\nz\n"
    "- a\n\ttext\n" " * a\n\ttext\n" "    - a\n\ttext\n" "- a\n\t- b\n        - c\n"
    "#+begin: u\n" "#+begin:v\ntext\n" "#+begin:\ntext\n" "#+begin:v\nx\n#+end:\n"
    "text\n#+foo[a]: c\n" "text\n#+caption[a b]: c\n" "text\n#+results[a]: c\n"
    "\\begin{a} x \\end{a}\ntext\n" "\\begin{a}\nq \\end{a}\ntext\n"
    "\\begin{a}\n\\begin{b}\nq \\end{b}\ntext\n"
    "CLOCK: [2024-01-01 Mon 10:00]\n" "CLOCK: => 1:30\n"
    "text\nCLOCK: [2024-01-01 Mon 10:00]--[2024-01-01 Mon 11:30] =>  1:30\n"
    "#+name: n\n[fn:1] a\n#+begin:v\nx\n#+end:\n"
    "#+begin_quote\n#+caption[a b]: c\n#+end_quote\n")
  "Texts after which the native engine still answers.")

(defconst perf-org-native--given-up
  '("CLOCK: x\n" "text\nCLOCK:\nmore\n" "clock: [2024-01-01 Mon 10:00]\n"
    "CLOCK: [2024-01-01 Mon 10:00]--[2024-01-01 Mon 11:30]\n"
    "+--+--+\n| a | b |\n+--+--+\n" "text\n+--+\nmore\n"
    "a\n \r\nb\n" "#+begin: x\nq\n#+end\n" "#+begin: x\nq\n#+end\nz\n#+end:\n")
  "Texts whose section the Lisp parser must read, all but its headline.")

(defun perf-org-native--answers-p (pos)
  "Return non-nil if the native engine answers for the element at POS."
  (let ((org-romacs-native-engine t))
    (not (eq 'fallback (org-romacs-engine--at-point pos nil)))))

(defun perf-org-native--places (native)
  "Return the places of the element at point and its ancestors.
Ask the NATIVE engine, or the Lisp parser with its cache off: a filled
cache would keep the native engine from answering later."
  (let ((org-romacs-native-engine native)
        (org-element-use-cache native))
    (mapcar (lambda (node)
              (list (org-element-type node)
                    (org-element-begin node) (org-element-end node)
                    (org-element-contents-begin node) (org-element-contents-end node)
                    (org-element-post-affiliated node)))
            (org-element-lineage (org-element-at-point) nil t))))

(defun perf-org-native--compare-places (text)
  "Compare the places at every line of TEXT, in a section with text around it.
Return how many lines the native engine answered, and whether the last."
  (with-temp-buffer
    (insert "* A\nbefore\n\n" text "\n\n\nafter\n")
    (org-mode)
    (goto-char (point-min))
    (let ((count 0) last)
      (while (not (eobp))
        (unless (looking-at-p "[ \t]*$")
          (let ((pos (point)))
            (setq last (perf-org-native--answers-p pos))
            (when last
              (cl-incf count)
              (ert-info ((format "%S at %d" (buffer-string) pos))
                (should (equal (perf-org-native--places t)
                               (perf-org-native--places nil)))))
            (goto-char pos)))
        (forward-line 1))
      (cons count last))))

(ert-deftest perf-org-native-odd-lines-keep-places ()
  "Lines that only look like a start leave the elements around them in place."
  (dolist (text perf-org-native--repaired)
    (ert-info (text :prefix "text: ")
      (should (cdr (perf-org-native--compare-places text)))))
  (dolist (text perf-org-native--given-up)
    (ert-info (text :prefix "text: ")
      (should (equal '(1) (perf-org-native--compare-places text))))))

(ert-deftest perf-org-native-lone-keywords-keep-what-follows ()
  "Keywords above a comment or clock belong to nothing, so no drawer below is special."
  (dolist (line '("# c" "CLOCK: [2024-01-01 Mon 10:00]"))
    (let ((text (concat "#+name: n\n" line "\n:PROPERTIES:\n:a: 1\n:END:\ntext\n")))
      (ert-info (text :prefix "text: ")
        (should (equal (perf-org-native--scan-lines text t)
                       (perf-org-native--scan-lines text nil)))))))

(defconst perf-org-native--odd-lines
  (vconcat
   perf-org-native--repaired
   '("" "" "" "text" "  text" "# c" ": f" "-----" "| t | u |" "#+tblfm: $1=2" "*" "** s"
     "- a" "  - b" "\t1. c" "+ d :: e" "  * f" "2) g" "1. [@3] h" "a. j"
     "#+begin_quote" "#+End_Quote" "#+begin_src sh" "#+end_src" "#+begin_note :o x  "
     "#+end_note" "#+begin_verse" "#+end_verse" "#+begin: x y z  " "#+BEGIN: q" "#+begin:"
     "#+end:" "#+end" "\\begin{eq}" "\\BEGIN{eq}" "\\end{EQ}" "  \\end{eq}" "z \\end{eq} "
     ":drw:" ":end:" "  :END:" ":PROPERTIES:" ":a: 1" "[fn:1] n" "[fn:2]" " [fn:3] o"
     "#+name: n" "#+caption[a [b]: c" "#+caption[a] b]: c" "#+CAPTION[: c" "#+results[a[]: r"
     "#+attr_: k" "#+attr_a.b: k" "#+title: t" "#+call: f(x)" "#+a:b: c" "#+x" "CLOCK: x"
     "x\\\\" "x\\\\\\" "\\\\  " "\\alpha\\\\" "$x$ \\(a\\)" "*b\\\\*" "[[a][b\\\\]]" "%%(foo)"
     "+--+--+" "<2024-01-01 Mon> x" "[1/2] [50%]" "καλημέρα"))
  "Lines that open, close or only look like something.")

(defconst perf-org-native--odd-pieces
  ["a" "λ" " " " " "*" "*" "/" "_" "^" "=" "~" "+" "\\" "\\\\" "$" "{" "}" "[" "]" "[["
   "][" "]]" "(" ")" "\\(" "\\)" "\\alpha" "\\foo" "\\_ " "<<" ">>" "<" ">" "[fn:1]" "[fn:"
   ":" "http://a.bc" "file:xy" "[1/2]" "<2024-01-01 Mon>" "@@html:" "@@" "{{{m(a)}}}"
   "src_sh{" "call_f(x)" "[cite:@k]" "|" "." "," "-" "1" "\n" "\n"]
  "Pieces that open, close or only look like an object.")

(defun perf-org-native--random-text (pieces count separator)
  "Join about COUNT random PIECES with SEPARATOR, below a headline."
  (concat "* A\n"
          (mapconcat (lambda (_) (aref pieces (random (length pieces))))
                     (make-list (1+ (random count)) nil) separator)
          "\n"))

(ert-deftest perf-org-native-random-texts ()
  "Random small texts, always the same, read alike in both parsers."
  (random "perf-org-native-texts")
  (let ((built 0))
    (dotimes (i 240)
      (let* ((text (if (cl-evenp i)
                       (perf-org-native--random-text perf-org-native--odd-lines 7 "\n")
                     (perf-org-native--random-text perf-org-native--odd-pieces 9 "")))
             (org-element-use-cache nil)
             (native (perf-org-native--parse text 'object t)))
        (when (cdr native) (cl-incf built))
        (ert-info (text :prefix "text: ")
          (should (equal (car native) (car (perf-org-native--parse text 'object nil))))
          (should (equal (perf-org-native--scan-lines text t)
                         (perf-org-native--scan-lines text nil)))
          (should (equal (perf-org-native--scan-context text t)
                         (perf-org-native--scan-context text nil))))))
    (should (> built 40))))

(provide 'perf-org-native-positions-tests)
;;; perf-org-native-positions-tests.el ends here
