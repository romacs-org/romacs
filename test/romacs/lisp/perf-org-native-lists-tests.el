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

(ert-deftest perf-org-native-random-lists-in-whole-parses ()
  "Random lists, always the same, give the tree that Lisp gives, most of it natively."
  (random "perf-org-native-list-trees")
  (let ((native 0))
    (dotimes (i 160)
      (with-temp-buffer
        (insert (perf-org-native--list-text))
        (let ((inhibit-message t)) (org-mode))
        (when (zerop (% i 4))
          (forward-line (- (random (count-lines 1 (point-max)))))
          (narrow-to-region (pos-bol) (point-max)))
        (ert-info ((format "%S" (buffer-string)))
          (pcase-dolist (`(,granularity . ,keep)
                         '((object) (object . t) (element) (element . t) (greater-element)))
            (should-not (perf-org-native--parse-difference granularity keep))))
        (let ((parsed (romacs-org--parse-region (point-min) (point-max) 'object
                                                (org-romacs-engine--config))))
          (when (and (consp parsed) (org-element-map (car parsed) 'item #'identity nil t)
                     (not (assq 'section (mapcar #'car (cdr parsed)))))
            (cl-incf native)))))
    (should (> native 80))))

(ert-deftest perf-org-native-odd-lists-in-whole-parses ()
  "Lists that Lisp ends in its own way give the tree that Lisp gives."
  (dolist (text '("- a\n\r \n- b\n" "- a\n  #+begin_a.b\n- b\n  #+end_axb\n"
                  "- a \\\\\n  b\n- t \\\\ :: x\n" "- a :: b\n- [[id:x][c]] :: d\n\n\n- e :: f\n"
                  "- a\n  #+begin_é\n- b\n  #+end_É\n" "- a ::\r\n" "- a\n  -----\r\n"
                  "- <%%(diary-float t 2 1)> :: x\n" "- [100000/200000] :: [1234567890123456%]\n"
                  "- a\n  #+begin_export\n  x\n  #+end_export\n" "#+begin_export html x\ny\n#+end_export\n"
                  "#+begin_export htmlé\ny\n#+end_export\n" "- [cite/a/b:@k] :: [cite/:@k] [cite/a[b:@k]]\n"
                  "- a\n  #+begin_quote\rx\n- b\n  #+end_quote\n" "- a\n  #+é: value\n"
                  "- HTTPS://example.org :: x\n"
                  "- a\n  | b |\n#+tblfm: $1=2\n" "- a\n  #+begin_x:\n" "- a\n  #+begin_example \n  #+end_example\n"
                  "- +s+\u00a0 =v=\u200b\f~c~\n" "- <2024-01-01]\n"))
    (with-temp-buffer
      (insert text)
      (let ((inhibit-message t)) (org-mode))
      (dolist (granularity '(object element))
        (dolist (case-fold-search '(nil t))
          (ert-info (text)
            (should-not (perf-org-native--parse-difference granularity nil))))))))

(ert-deftest perf-org-native-huge-counter-is-lisps ()
  "Lisp reads the counter that no fixnum holds."
  (with-temp-buffer
    (insert "1. [@12345678901234567890] a\n")
    (let ((inhibit-message t)) (org-mode))
    (should (equal (perf-org-native--list-facts 5 t) (perf-org-native--list-facts 5 nil)))))

;; A list was once read again for each that follows it, and an unclosed drawer
;; or a line full of ^M was searched again for each line or character.
(defun perf-org-native--costs (text)
  "Return the instructions to colour TEXT and to find the element at its end."
  (with-temp-buffer
    (insert text)
    (let ((inhibit-message t) (org-element-use-cache nil))
      (org-mode)
      (mapcar (lambda (work)
                (let ((least most-positive-fixnum))
                  (dotimes (_ 3 least)
                    (font-lock-flush)
                    (let ((start (romacs-instructions)))
                      (funcall work)
                      (setq least (min least (- (romacs-instructions) start)))))))
              (list #'font-lock-ensure
                    (lambda () (org-element-at-point (- (point-max) 3))))))))

(ert-deftest perf-org-native-odd-lists-cost-what-they-hold ()
  "Twice the text costs about twice as much to colour and to look things up in."
  (dolist (shape
           (list
            ;; Each falling item starts a list of its own with all rows below it.
            (lambda (n) (concat (mapconcat (lambda (i) (make-string (- n i) ?\s))
                                           (number-sequence 1 n) "- fall\n")
                                "- fall\n" (apply #'concat (make-list (* 8 n) "- flat\n"))))
            (lambda (n) (concat "- a\n  x" (make-string (* 200 n) ?\r) "y\n- b\n"))
            (lambda (n) (concat "- a\n" (apply #'concat (make-list (* 8 n) "  :NAME:\n"))
                                "- b\n\ntext\n"))))
    (cl-mapc (lambda (once twice)
               (ert-info ((format "%S" (seq-take (funcall shape 3) 40)))
                 (should (< twice (* 3 once)))))
             (perf-org-native--costs (funcall shape 100))
             (perf-org-native--costs (funcall shape 200)))))

(ert-deftest perf-org-native-open-citations-cost-what-they-hold ()
  "Twice the citation openers in a tag cost about twice as much to parse."
  (let ((cost (lambda (opener n)
                (with-temp-buffer
                  (insert "- " (apply #'concat (make-list n opener)) (make-string n ?\]) " :: x\n")
                  (let ((inhibit-message t) (org-element-use-cache nil) (least most-positive-fixnum))
                    (org-mode)
                    (dotimes (_ 3 least)
                      (let ((start (romacs-instructions)))
                        (org-element-parse-buffer)
                        (setq least (min least (- (romacs-instructions) start))))))))))
    (dolist (opener '("[cite/" "[cite/!:" "[cite/a:"))
      (should (< (funcall cost opener 8000) (* 3 (funcall cost opener 4000)))))))

(ert-deftest perf-org-native-uneven-tabs-count-as-in-lisp ()
  "A blank before a tab puts an item one column below the tab alone."
  (with-temp-buffer
    (insert "- Parent [0/0]\n\t- [ ] A\n \t- [X] B\n")
    (let ((inhibit-message t)) (org-mode))
    (goto-char 5)
    (org-update-checkbox-count)
    (should (equal (buffer-substring 1 15) "- Parent [0/1]"))))

(ert-deftest perf-org-native-link-in-a-tag-is-a-link ()
  "A link in an item's tag, or on both sides of its end, works as any other."
  (dolist (text '("- [[https://e.org][Docs]] :: text\n" "- Term :: [[https://e.org][Docs :: B]]\n"))
    (with-temp-buffer
      (insert text)
      (let ((inhibit-message t)) (org-mode))
      (font-lock-ensure)
      (search-backward "Docs")
      (ert-info (text)
        (should (equal (get-text-property (point) 'help-echo) "LINK: https://e.org"))
        (should (eq (get-text-property (point) 'mouse-face) 'highlight))
        (should (equal (get-text-property (point) 'face) '(org-link org-list-dt)))
        (should (invisible-p (1- (point))))))))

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
