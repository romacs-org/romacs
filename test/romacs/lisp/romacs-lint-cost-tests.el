;;; romacs-lint-cost-tests.el --- List traversal costs -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-lint-snippet)
(require 'romacs-lint-modules)

(defun romacs-lint-cost-tests--hints (&rest forms)
  "Return source diagnostics for FORMS as a single file."
  (mapcar #'caddr
          (romacs-lint-modules-source-findings
           (mapcar (lambda (form) (cons 1 form)) forms))))

(ert-deftest romacs-lint-cost-shadowed-builders ()
  (dolist (rhs '((append ys (list x)) (concat ys x)
                 (nconc ys (list x)) (nconc (list x) ys (list x))))
    (ert-info ((prin1-to-string rhs))
      (let* ((definition `(defun ,(car rhs) (&rest args) args))
             (body `(defun collect-items (xs)
                       (let (ys) (dolist (x xs ys) (setq ys ,rhs)))))
             (code (mapconcat #'prin1-to-string (list definition body) "\n"))
             (draft (romacs-lint-sources (list (cons nil code)))))
        (should (= 1 (length (romacs-lint-cost-tests--hints body))))
        (should-not (romacs-lint-cost-tests--hints definition body))
        (should-not (cl-find "complexity" (plist-get draft :findings)
                             :key (lambda (item) (plist-get item :rule)) :test #'equal)))))
  (should-not (romacs-lint-cost-tests--hints
               '(defun nconc (&rest args) args)
               '(dolist (x xs) (setq ys (nconc ys (list x))) (length ys)))))

(ert-deftest romacs-lint-cost-shared-tails ()
  ;; calendar-check-holidays appends the borrowed tail of each entry.
  (dolist (form '((dolist (h holidays) (setq names (append names (cdr h))))
                  (dolist (x xs) (nconc names (list x)))))
    (let ((hints (romacs-lint-cost-tests--hints form)))
      (should (= 1 (length hints)))
      (should (string-match-p "; fix: .*order.*shared tails" (car hints)))
      (should-not (string-match-p "reverse\\|tail pointer" (car hints))))))

(ert-deftest romacs-lint-cost-indexed-tails ()
  ;; eshell-ls-find-column-lengths writes through the tail.
  ;; vc-annotate-compcar reads its first entry.
  (dolist (form '((while (< j len)
                    (setcar (nthcdr j newfiles) file)
                    (setq j (1+ j) i (1+ i)))
                  (while (and tmp-cons (< (car tmp-cons) threshold))
                    (setq tmp-cons (car (nthcdr i a-list)))
                    (setq i (+ i 1)))
                  (dotimes (i size) (setcar (nthcdr i xs) i))
                  (cl-loop for i below size collect (nthcdr i xs))))
    (ert-info ((prin1-to-string form))
      (let ((hints (romacs-lint-cost-tests--hints form)))
        (should (= (length hints) 1))
        (should (string-prefix-p "[complexity] `nthcdr'" (car hints)))
        (should (string-match-p "; fix: .*cdr" (car hints)))))))

(ert-deftest romacs-lint-cost-tail-controls ()
  (dolist (form '((while stack (setq stack (nthcdr i stack)) (cl-incf i))
                  (while xs (cl-incf i) (nthcdr i xs) (pop xs))
                  (dotimes (i size) (nthcdr 2 xs))
                  (dotimes (i 3) (nthcdr i xs))
                  (dotimes (i size) (let ((i 1)) (nthcdr i xs)))
                  (dotimes (i size) (let ((xs (next))) (nthcdr i xs)))
                  (dotimes (i size) (setq xs (next)) (nthcdr i xs))
                  (cl-loop for i from 0 for xs in rows collect (nthcdr i xs))
                  (dotimes (i size) (nthcdr i (next)))
                  (dotimes (i size) '(nthcdr i xs))
                  (while more (while copy (nthcdr i xs) (setq copy nil))
                         (cl-incf i))))
    (ert-info ((prin1-to-string form))
      (should-not (romacs-lint-cost-tests--hints form))))
  (should-not (romacs-lint-cost-tests--hints
               '(defun nthcdr (i xs) nil) '(dotimes (i size) (nthcdr i xs)))))

(ert-deftest romacs-lint-cost-repeated-tail-use ()
  ;; widget-choose already gets a hint for the same indexed read.
  (let ((hints (romacs-lint-cost-tests--hints
                '(dotimes (i size)
                   (when (stringp (nth i x))
                     (setcar (nthcdr i x) (car (nthcdr i x))))))))
    (should (= 1 (length hints)))
    (should (string-match-p "`nth'" (car hints))))
  (should (= 1 (length (romacs-lint-cost-tests--hints
                        '(dotimes (i size)
                           (setcar (nthcdr i x) (car (nthcdr i x)))))))))

(ert-deftest romacs-lint-cost-distinct-lists ()
  (dolist (form '((dotimes (i size) (setcar (nthcdr i xs) (nth i ys)))
                  (dotimes (i size) (nthcdr i xs) (let ((xs (next))) (nth i xs)))))
    (let ((hints (romacs-lint-cost-tests--hints form)))
      (should (= 2 (length hints)))
      (should (cl-some (lambda (hint) (string-match-p "`nthcdr'.*on `xs'" hint)) hints)))))

;;;; Loops that only look repeated

(ert-deftest romacs-lint-cost-advancing-copies ()
  "Copies overlap only when their start stays put."
  (dolist (form '(;; romacs-agent-term-wait--unwrap-region
                  (while (< pos end)
                    (let ((next (or (next-single-property-change pos 'wrap nil end) end)))
                      (unless (get-text-property pos 'wrap)
                        (push (buffer-substring-no-properties pos next) chunks))
                      (setq pos next)))
                  ;; romacs-list--tick
                  (while (setq at (text-property-not-all at (point-max) 'live nil))
                    (let ((end (next-single-property-change at 'live nil (point-max))))
                      (buffer-substring-no-properties at end)
                      (setq at (+ at (length cell)))))
                  ;; The next start is a step past the end of this copy.
                  (while (setq e (search-forward "," nil t)) (push (buffer-substring p e) out) (setq p (1+ e)))
                  (while (setq e (search-forward "," nil t)) (push (buffer-substring p e) out) (setq p (+ e 1)))
                  (while (setq e (search-forward "," nil t)) (push (buffer-substring p e) out) (setq p (+ 1 e)))
                  ;; romacs-icons-dired--fontify
                  (while (< (point) end)
                    (when-let* ((name (move)) (stop (move-end)))
                      (buffer-substring-no-properties name stop))
                    (forward-line 1))
                  ;; romacs-agent-log-attach--write
                  (dolist (link links)
                    (pcase-let ((`(,beg ,end ,file) link))
                      (buffer-substring beg end)))))
    (ert-info ((prin1-to-string form))
      (should-not (romacs-lint-cost-tests--hints form))))
  (dolist (form '((while (re-search-forward "x" nil t) (push (buffer-substring start (point)) out))
                  (dolist (end ends) (push (buffer-substring start end) out))
                  (dolist (end ends) (push (buffer-substring (point-min) end) out))
                  ;; The end stays, or the start hardly moves.
                  (while more (push (buffer-substring p (point-max)) out) (setq p (next p)))
                  (while more (let ((p (next))) (push (buffer-substring p (point-max)) out)))
                  (while more (push (buffer-substring p end) out) (setq p (1+ p)))
                  (while more (push (buffer-substring p end) out) (setq p (+ p 1)))
                  (while more (push (buffer-substring p end) out) (setq p (+ 1 p)))
                  (while more (setq p (or p (point))) (push (buffer-substring p end) out))
                  (while more (setq p (point-min)) (push (buffer-substring p end) out))))
    (ert-info ((prin1-to-string form))
      (should (= 1 (length (romacs-lint-cost-tests--hints form)))))))

(ert-deftest romacs-lint-cost-short-searches ()
  "A walk up a chain of parents and a loop over windows search short lists."
  (dolist (form '(;; romacs-agent-tools--under-p
                  (while (and id (not (member id seen))) (push id seen) (setq id (parent id)))
                  ;; romacs-layer-anchored-window
                  (while (and window (not (memq window seen)))
                    (setq window (anchor (car (push window seen)))))
                  (dolist (x xs) (let* ((seen (list x)) (old (memq x seen))) (print old)) (push x seen))
                  ;; romacs-agent-log--headers-refresh
                  (dolist (window (window-list-1 nil 'nomini 'visible))
                    (let ((buffer (window-buffer window)))
                      (unless (memq buffer seen) (push buffer seen))))))
    (ert-info ((prin1-to-string form))
      (should-not (romacs-lint-cost-tests--hints form))))
  (dolist (form '((dolist (id ids) (unless (member id seen) (push id seen)))
                  (while ids (let ((id (pop ids))) (unless (member id seen) (push id seen))))
                  ;; recentf, info-look and url-util rewrite the key they were given.
                  (while (setq item (pop items))
                    (setq item (downcase item))
                    (unless (member item seen) (push item seen)))
                  (while more (setq n (1+ n)) (unless (memq n seen) (push n seen)))
                  ;; Siblings are as many as they like, unlike parents.
                  (while node (unless (memq node seen) (push node seen)) (setq node (next-sibling node)))
                  (while node (unless (memq node seen) (push node seen)) (setq node (cddr node)))
                  (while node (unless (memq node seen) (push node seen)) (setq node (dom-next node)))
                  (while node (unless (memq node seen) (push node seen)) (setq node (tree-sibling-after node)))
                  ;; `let' binds `seen' for its body alone.
                  (dolist (x xs) (let ((seen (list x)) (old (memq x seen))) (print old)) (push x seen))
                  ;; Two keys an item add up over the items.
                  (dolist (i items)
                    (dolist (k '(:a :b))
                      (let ((v (plist-get i k))) (unless (member v seen) (push v seen)))))))
    (ert-info ((prin1-to-string form))
      (should (= 1 (length (romacs-lint-cost-tests--hints form)))))))

(provide 'romacs-lint-cost-tests)
;;; romacs-lint-cost-tests.el ends here
