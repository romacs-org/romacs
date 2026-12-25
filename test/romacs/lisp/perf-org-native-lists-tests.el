;;; perf-org-native-lists-tests.el --- Native Org lists read as Lisp's do  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Plain lists and items at point, with the `:structure' that list commands
;; edit from.

;;; Code:

(require 'ert)
(require 'perf-org-native-test-support)

(defconst perf-org-native--list-lines
  ["- a" "- b :: c" "- a :: b :: c" "  - n" "    - d :: e" "\t- tab" "\t\t+ two" " * st" "* s x"
   "1. one" "  3. x :: y" "1. [@4] c" "- [@c] l" "- [@start:7] s" "- [ ] o" "- [X] x" "- [x] y"
   "- [-] t :: g" "- [ ]x" "- [@3] [X] q :: r" "-" "  -" "- # not" "- #+begin_src sh" "- - in"
   "-   :: x" "- a ::" "- a  ::  " "-\ta" "- καλημέρα :: λ" "a. alpha" "" "" "" "" "text" "  text"
   "    deep" "\ttab" "  | t | u |" "  #+begin_quote" "  - q" "  #+end_quote" "#+end_quote"
   "  #+begin_src sh" "- src" "  #+end_src" "  :drw:" "  :end:" "  # c" "  #+name: n" "[fn:1] n"
   "  CLOCK: x" "  #+begin: u" "  #+end:" "  \f" "   - [ ] f" " - f" " \t- [X] m" "\t - m" " \ttext"
   "- [[https://e.org][D]] :: r" "- *b* [fn:1] =v= :: [[https://e.org]]" "  :\t[[https://e.org]]"
   "  #\tc" "  : f" "  :un:" "  :UN: x"]
  "Lines that make up lists, end them or only look like items.")

(defun perf-org-native--list-text ()
  "Return a random text of list lines, below a headline or not."
  (concat (if (zerop (random 3)) "" "* H\n")
          (mapconcat (lambda (_) (aref perf-org-native--list-lines
                                       (random (length perf-org-native--list-lines))))
                     (make-list (1+ (random 12)) nil) "\n")
          (if (zerop (random 3)) "" "\n")))

(defun perf-org-native--same-structures (element)
  "Say of each list and item around ELEMENT if it has the last one's `:structure'."
  (let ((structures (delq nil (mapcar (lambda (node) (org-element-property :structure node))
                                      (org-element-lineage element nil t)))))
    (cl-mapcar #'eq structures (cdr structures))))

(defun perf-org-native--list-facts (pos native)
  "Return all facts of the element at POS, read by the NATIVE engine or by Lisp."
  (let* ((org-romacs-native-engine native)
         (org-element-use-cache nil)
         (element (org-element-at-point pos)))
    (list (perf-org-native--elem-sig element) (perf-org-native--same-structures element))))

(ert-deftest perf-org-native-random-lists ()
  "Random lists, always the same, have the same nodes and structures in both parsers."
  (random "perf-org-native-lists")
  (let ((answered 0))
    (dotimes (_ 160)
      (with-temp-buffer
        (insert (perf-org-native--list-text))
        (let ((inhibit-message t)) (org-mode))
        (goto-char (point-min))
        (while (progn
                 (dolist (pos (list (point) (+ (point) (random (1+ (- (pos-eol) (point)))))))
                   (let ((native (perf-org-native--list-facts pos t)))
                     (when (and (assq 'item (car native))
                                (let ((org-element-use-cache nil)
                                      (org-romacs-native-engine t))
                                  (not (eq 'fallback (org-romacs-engine--at-point pos nil)))))
                       (cl-incf answered))
                     (ert-info ((format "%S at %d" (buffer-string) pos))
                       (should (equal native (perf-org-native--list-facts pos nil))))))
                 (and (zerop (forward-line 1)) (not (eobp)))))))
    (should (> answered 800))))

(ert-deftest perf-org-native-huge-counter-is-lisps ()
  "Lisp reads the counter that no fixnum holds."
  (with-temp-buffer
    (insert "1. [@12345678901234567890] a\n")
    (let ((inhibit-message t)) (org-mode))
    (should (equal (perf-org-native--list-facts 5 t) (perf-org-native--list-facts 5 nil)))))

(ert-deftest perf-org-native-uneven-tabs-count-as-in-lisp ()
  "A blank before a tab puts an item one column below the tab alone."
  (with-temp-buffer
    (insert "- Parent [0/0]\n\t- [ ] A\n \t- [X] B\n")
    (let ((inhibit-message t)) (org-mode))
    (goto-char 5)
    (org-update-checkbox-count)
    (should (equal (buffer-substring 1 15) "- Parent [0/1]"))))

(ert-deftest perf-org-native-list-lookup-stays-cheap ()
  "A lookup in a long, deep list reads the list once, not once a level."
  (let ((cost (lambda (depth)
                (with-temp-buffer
                  (dotimes (i 400)
                    (insert (make-string (* 2 (% i depth)) ?\s) "- item\n"))
                  (let ((inhibit-message t) (org-element-use-cache nil))
                    (org-mode)
                    (let ((pos (- (point-max) 3)) (least most-positive-fixnum))
                      (dotimes (_ 5 least)
                        (let ((start (romacs-instructions)))
                          (org-element-at-point pos)
                          (setq least (min least (- (romacs-instructions) start)))))))))))
    (should (< (funcall cost 40) (* 4 (funcall cost 1))))))

(provide 'perf-org-native-lists-tests)
;;; perf-org-native-lists-tests.el ends here
