;;; perf-org-native-holes-tests.el --- Lisp fills what the native Org parser leaves out  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The native engine builds the tree of a document and leaves a hole wherever
;; only the Lisp parser reads the text right.  The tree must be the one Lisp
;; builds alone, whatever holes lie next to each other.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'perf-org-native-test-support)

(defconst perf-org-native--titles
  ["Plain" "TODO [#A] With *bold* :tag:" "$5 and $6" "At <2024-01-01 Mon> \\alpha" "" "DONE"
   "COMMENT x_1 :a:b:" "[1/2] http://a.bc/x*y* z" "Ελληνικά /πλάγια/ ^{b}" ":t:"
   "x [#A] COMMENT h" "TODO x [#b] y :t:" "[#A] [#B] two" "COMMENT [#1] y" "[#C]x" "a [#64] b [#99]"
   "=code= $x$ and [#A]" "$5 $6 ~a~" "[#A] COMMENT" "COMMENT DONE z" "todo comment x" "TODO  [#A]  COMMENT  w  :a:" "x :a: y :b:" "TODO TODO"]
  "Titles, plain and odd.")

(defconst perf-org-native--blank-run (concat (make-string 300 ?\n) " \t\n")
  "More blank lines than the engine reads ahead below a headline.")

(defconst perf-org-native--openers
  ["" "" "\n" "\n\n" "SCHEDULED: <2024-01-01 Mon>\n" "DEADLINE: <2024-01-01 Mon> CLOSED: [2024-01-02 Tue]\n"
   ":PROPERTIES:\n:ID: x\n:END:\n" "SCHEDULED: <2024-01-01 Mon>\n:PROPERTIES:\n:ID: x\n:END:\n"
   "# comment\n:PROPERTIES:\n:ID: x\n:END:\n" "#+title: T\n"]
  "What may stand right below a headline or at the top of a document.")

(defconst perf-org-native--blocks
  ["src sh" "example" "export html" "comment" "quote" "center" "verse" "note"]
  "What can follow `#+begin_'.")

(defconst perf-org-native--block-lines
  [",* x\n" "  ,* x\n" ",#+end_src\n" ",,* x\n" ",,,#+y\n" ",x\n" ",#x\n" "\n" "x *b*\n"]
  "Lines of a block, most of them escaped.")

(defconst perf-org-native--chunks
  ["Some *ordinary* text, =code=.\n" "Two lines\nof /text/.\n" "[[https://a.bc/d][a *link*]]\n"
   "Prices $5 and $6.\n" "See http://a.bc/x*y* z.\n" "A_1 \\alpha{} [fn:1] {{{m(a)}}}\n" "λόγος ^{α} x_é\n"
   "| a | $1 $2 | [1/2] |\n|---+---|\n|  | \\beta | *b* |\n" "| a |\n#+tblfm: $1=2\n"
   "- item\n  - inner *b*\n    text\n- [X] tag :: x\n" "1. one\n\n   two\n2. [@4] three\n" "* \n" "*"
   "[fn:1] A note\n  with \\alpha.\n" "[fn:2] Another.\n\n\n" "[cite:@k] src_sh[:a b]{ls} call_f(x) @@html:b@@ <https://a.b/c> [[https://a.b/c]]\n"
   "https://a.b/c [[id:x]] [[file:x]] \\frac12 \\begin x\n" "#+begin_verse\na_1\n  b $x$\n#+end_verse\n"
   "#+begin_quote\nq \\alpha\n\n- in a quote\n#+end_quote\n" "#+begin_quote\nplain *q*\n#+end_quote\n"
   ":drw:\ntext http://a.bc/a(b)c\n:end:\n" "#+begin: x y\n$a$ b\n#+end:\n" "#+begin: x\ny\n#+end\n"
   "#+caption: c\n[[file:a.png]]\n" "#+begin_src sh -n\nls\n#+end_src\n" "#+begin_src sh\nls\n#+end_src\n"
   "\\begin{eq}\nx\n\\end{eq}\n" "CLOCK: x\n" "CLOCK: [2024-01-01 Mon 10:00]\n" "+--+\n" "%%(diary)\n"
   "# comment\n" ": fixed\n" "-----\n" "\n" "\n" "\n\n" "text"]
  "Pieces of a section, ordinary and odd.")

(defun perf-org-native--pick (choices)
  "Return one of the vector CHOICES."
  (aref choices (random (length choices))))

(defun perf-org-native--recase (text)
  "Return TEXT, sometimes with its keywords and block names in another case."
  (let ((case-fold-search t)
        (recase (perf-org-native--pick [identity identity upcase downcase capitalize])))
    (replace-regexp-in-string
     "#\\+[a-z_]+\\|:[a-z]+:\\|\\\\\\(?:begin\\|end\\){[a-z]+}\\|\\<[a-z]+\\(?::\\|_[a-z]*[[{(]\\)"
     recase text t t)))

(defun perf-org-native--block ()
  "Return a random block, most lines of it escaped."
  (let ((kind (perf-org-native--pick perf-org-native--blocks)))
    (format "#+begin_%s\n%s#+end_%s\n" kind
            (mapconcat (lambda (_) (perf-org-native--pick perf-org-native--block-lines))
                       (make-list (random 4) nil) "")
            (car (split-string kind)))))

(defun perf-org-native--opener ()
  "Return what stands right below a headline, rarely after many blank lines."
  (concat (if (zerop (random 12)) perf-org-native--blank-run "")
          (perf-org-native--pick perf-org-native--openers)))

(defun perf-org-native--random-document (headings)
  "Return a document of about HEADINGS nested sections of mixed pieces."
  (let ((body (lambda ()
                (apply #'concat
                       (mapcar #'perf-org-native--recase
                               (cons (perf-org-native--opener)
                                     (mapcar (lambda (_)
                                               (if (zerop (random 8)) (perf-org-native--block)
                                                 (perf-org-native--pick perf-org-native--chunks)))
                                             (make-list (random 6) nil))))))))
    (concat (funcall body)
            (mapconcat (lambda (_)
                         (format "\n%s %s\n%s" (make-string (1+ (random 4)) ?*)
                                 (perf-org-native--pick perf-org-native--titles)
                                 (funcall body)))
                       (make-list (random (1+ headings)) nil) ""))))

;; Narrowing keeps whole lines: the engine leaves a cut one to Lisp.
(defun perf-org-native--narrow-somewhere ()
  "Narrow to some whole lines, with the last newline or without."
  (goto-char (1+ (random (point-max))))
  (let ((beg (line-beginning-position)))
    (forward-line (random (1+ (count-lines beg (point-max)))))
    (narrow-to-region beg (if (zerop (random 2)) (line-end-position) (point)))))

(defun perf-org-native--document-difference (text &optional narrow)
  "Return a difference between the parsers over TEXT, or nil.
Look at a random part of it if NARROW."
  (with-temp-buffer
    (insert text)
    (let ((org-inhibit-startup t) (inhibit-message t)) (org-mode))
    (when narrow (perf-org-native--narrow-somewhere))
    (cl-loop for (granularity . keep) in
             '((object) (object . t) (element) (element . t) (greater-element) (headline . t))
             thereis (when-let* ((found (perf-org-native--parse-difference granularity keep)))
                       (cons (buffer-string) found)))))

(ert-deftest perf-org-native-random-documents ()
  "Random documents of ordinary and odd pieces, always the same, read alike."
  (random "perf-org-native-documents")
  (dotimes (i 60)
    (let ((text (perf-org-native--random-document 6)))
      (ert-info (text :prefix "text: ")
        (should-not (perf-org-native--document-difference text (zerop (% i 3))))))))

(ert-deftest perf-org-native-cut-lines-are-lisp ()
  "A narrowing that cuts a line or shows blanks leaves the parse to Lisp."
  (dolist (part '((2 . 9) (1 . 2) (1 . 6) (12 . 14)))
    (with-temp-buffer
      (insert "** A b\ntext\n \t")
      (org-mode)
      (narrow-to-region (car part) (cdr part))
      (should (eq 'fallback (org-romacs-engine--parse-buffer nil nil nil))))))

(ert-deftest perf-org-native-holes-are-small ()
  "Odd text costs its own paragraph, tag or cell, and an odd element its section."
  (with-temp-buffer
    (insert "* A $1 $2\nplain\n\nodd $1 $2\n\n| a | $1 $2 |\n* B\nplain\n* C\nCLOCK: x\n** D\n- $1 $2 :: *b*\n  - odd $1 $2\n\n  #+begin_quote\n  - q\n  #+end_quote\n")
    (org-mode)
    (should (equal (mapcar (lambda (hole)
                             (list (org-element-type (car hole))
                                   (buffer-substring (nth 1 hole) (nth 2 hole))))
                           (cdr (romacs-org--parse-region (point-min) (point-max) 'object
                                                          (org-romacs-engine--config))))
                   '((paragraph "odd $1 $2\n") (table-cell "$1 $2")
                     (section "CLOCK: x\n") (item "$1 $2") (paragraph "odd $1 $2\n"))))))

(provide 'perf-org-native-holes-tests)
;;; perf-org-native-holes-tests.el ends here
