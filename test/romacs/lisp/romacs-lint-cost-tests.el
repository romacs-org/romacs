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
  ;; The `nth' already gets a hint for the same indexed read.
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

;;;; What counts as a loop

(ert-deftest romacs-lint-cost-loop-forms ()
  "Growth is seen in every loop macro and in a lambda a mapping function runs."
  (dolist (form '((mapc (lambda (x) (unless (member x seen) (push x seen))) xs)
                  (maphash #'(lambda (k _) (unless (member k seen) (push k seen))) table)
                  (seq-do (lambda (x) (setq text (concat text x))) xs)
                  (sort xs :key (lambda (x) (setq text (concat text x))))
                  ;; The name of a function is no list of a known length.
                  (seq-sort-by 'car (lambda (a _) (setq text (concat text a))) xs)
                  (seq-reduce (lambda (text x) (concat text x)) xs "")
                  (pcase-dolist (`(,x . ,_) xs) (unless (member x seen) (push x seen)))
                  (seq-doseq (x xs) (unless (member x seen) (push x seen)))
                  (dolist-with-progress-reporter (x xs) "Reading" (setq text (concat text x)))
                  (while-let ((x (pop xs))) (unless (member x seen) (push x seen)))
                  (cl-loop for text = "" then (concat text x) for x in xs)
                  (named-let next ((xs xs) (seen nil))
                    (unless (member (car xs) seen) (next (cdr xs) (cons (car xs) seen))))
                  (seq-do-indexed (lambda (x i) (use x (nth i ys))) xs)
                  (seq-map-indexed (lambda (x i) (list x (nth i ys))) xs)
                  (cl-loop for x across xs using (index i) do (use x (nth i ys)))))
    (ert-info ((prin1-to-string form))
      (should (= 1 (length (romacs-lint-cost-tests--hints form))))))
  (dolist (form '(;; Nothing here says how often these run.
                  (dolist (x xs) (add-hook 'h (lambda () (setq text (concat text x)))))
                  ;; Each turn has its own.
                  (dolist (x xs) (setq x (concat x "/")))
                  (mapcar (lambda (x) (push 1 x) (member y x)) xs)
                  (seq-do-indexed (lambda (x i) (use i (nth x ys))) xs)
                  (cl-loop for k being the hash-keys of table using (hash-values v) do (use k (nth v ys)))))
    (ert-info ((prin1-to-string form))
      (should-not (romacs-lint-cost-tests--hints form)))))

(ert-deftest romacs-lint-cost-unchanged-scans ()
  "A Lisp call for each item of a list no turn changes is one index away."
  (cl-flet ((hints (&rest body) (romacs-lint-cost-tests--hints `(defun trial (xs text) ,@body))))
    (dolist (form '(;; romacs-agent-log-images-links
                    (let ((code (ranges text)) (at 0))
                      (while (string-match "x" text at)
                        (let ((beg (match-beginning 0)))
                          (setq at (match-end 0))
                          (unless (seq-some (lambda (range) (< beg (cdr range))) code) (use beg)))))
                    ;; gnosis-anki--resolve-field-values
                    (dolist (x xs) (cl-position x text :test #'equal))
                    ;; Its length is at hand, its items are not.
                    (dolist (x xs) (use (aref text 0)) (cl-position x text :test #'equal))
                    (seq-remove (lambda (x) (seq-find (lambda (y) (equal x y)) text)) xs)
                    ;; Two items a turn still add up over the turns outside.
                    (dolist (x xs) (dolist (k '(:a :b)) (seq-find (lambda (y) (eq (plist-get x k) y)) text)))
                    (let ((seen nil))
                      (dolist (x xs) (unless (cl-find x seen :test #'near) (push x seen))))))
      (ert-info ((prin1-to-string form))
        (let ((found (hints form)))
          (should (= 1 (length found)))
          (should (string-match-p "calls Lisp for each item.*; fix: " (car found))))))
    (dolist (form '((dolist (x xs) (seq-some #'ready x))
                    (dolist (x xs) (let ((parts (split x))) (seq-some #'ready parts)))
                    (while (setq text (next text)) (seq-some #'ready text))
                    (dolist (x xs) (seq-some (lambda (k) (eq k x)) '(a b c)))
                    (let ((kinds '(a b c))) (dolist (x xs) (seq-find (lambda (k) (eq k x)) kinds)))
                    (dolist (window (window-list)) (seq-find (lambda (x) (eq x window)) xs))
                    (dolist (x xs) (seq-find (lambda (rule) (eq (car rule) x)) trial-rules))
                    (dolist (x xs) (member x text))))
      (ert-info ((prin1-to-string form))
        (should-not (hints form))))))

;;;; What does not add up

(ert-deftest romacs-lint-cost-started-anew ()
  "What each turn starts anew does not add up over the turns."
  (dolist (form '(;; pgtk-preedit-text
                  (dolist (part parts)
                    (setq atts nil)
                    (when (car part) (setq atts (append atts (list :foreground (car part)))))
                    (use atts))
                  (while (setq line (next-line)) (when wide (setq line (concat line " "))) (use line))
                  (dolist (x xs) (when x (setq seen (list x)) (push 1 seen) (member y seen)))
                  (dolist (x xs) (when (and x (setq seen (list x))) (push 1 seen) (member y seen)))
                  (dolist (x xs) (if (and x (setq seen (list x))) (progn (push 1 seen) (member y seen))))
                  (while (and more (setq seen (list (next)))) (push 1 seen) (member y seen))))
    (ert-info ((prin1-to-string form))
      (should-not (romacs-lint-cost-tests--hints form))))
  (dolist (form '(;; table-capture: only some turns start a new row.
                  (while more (if last (setq row nil) (setq row (append row (list (cell))))))
                  ;; The first arm of `and' may keep the others from running.
                  (dolist (x xs) (and new (setq row nil)) (setq row (append row (list x))))
                  (dolist (x xs) (if (and x (setq row (list x))) (use row) (setq row (append row (list x)))))
                  (while (not (and done (setq row nil))) (setq row (append row (list (cell)))))
                  (cl-loop until (and done (setq row nil)) do (setq row (append row (list (cell)))))
                  ;; make-translation-table-from-alist: the table keeps what it was given.
                  (dolist (x xs)
                    (setq val (aref table (car x)))
                    (setq val (nconc val (list (cdr x))))
                    (aset table (car x) val))
                  (dolist (x xs) (setq old text) (setq text (concat text x)))
                  (dolist (part parts) (setq row nil) (while more (setq row (append row (list (cell))))))))
    (ert-info ((prin1-to-string form))
      (should (= 1 (length (romacs-lint-cost-tests--hints form))))))
  ;; However many names a turn starts anew, the walk goes no deeper.
  (let ((resets (cl-loop for i below 3000 collect `(setq ,(intern (format "v%d" i)) nil))))
    (should (= 1 (length (romacs-lint-cost-tests--hints
                          `(dolist (x xs) ,@resets (push x v1) (member x v1) (setq text (concat text x)))))))))

;;;; What the rule itself costs

(ert-deftest romacs-lint-cost-large-forms ()
  "Generated code is as long as it likes, and is read once."
  (let* ((names (cl-loop for i below 3000 collect (intern (format "v%d" i))))
         (pattern (list '\` (mapcar (lambda (name) (list '\, name)) names))))
    (dolist (form `((defun trial ,names (dolist (x v0) (setq v1 (concat v1 x))))
                    (dolist (x xs) (mapc (lambda ,names (setq text (concat text x))) xs))
                    (pcase-let ((,pattern xs)) (dolist (x v0) (setq v1 (concat v1 x))))
                    (cl-loop for ,names in xs do (setq text (concat text v0)))))
      (ert-info ((truncate-string-to-width (prin1-to-string form) 60))
        (should (cl-find "complexity" (plist-get (romacs-lint-code (prin1-to-string form)) :findings)
                         :key (lambda (item) (plist-get item :rule)) :test #'equal))))
    (let ((surveys 0) (survey (symbol-function 'romacs-lint-complexity--survey)))
      (cl-letf (((symbol-function 'romacs-lint-complexity--survey)
                 (lambda (form) (cl-incf surveys) (funcall survey form))))
        (romacs-lint-cost-tests--hints
         `(let* ,(mapcar (lambda (name) (list name '(list 1))) names) (let ((x '(1))) (push x v0)))))
      (should (= 1 surveys)))))

(ert-deftest romacs-lint-cost-runs-once ()
  "What a loop evaluates once, or on its way out, is not repeated."
  (dolist (form '(;; comp--range-union
                  (cl-loop with lows = (a) with highs = (b) for x in (nconc lows highs) collect x)
                  (cl-loop for x in xs do (push x out) finally return (if (= 1 (length out)) (car out) out))
                  ;; eshell-parse-arguments
                  (while more (when stuck (error "Stuck at %s" (buffer-substring here (point-max)))))
                  (catch 'done (while more (when found (throw 'done (buffer-substring start (point))))))
                  ;; message-insert-formatted-citation-line
                  (dolist (c (append (number-sequence ?a ?z) '(?_))) (unless (assq c spec) (push (list c) spec)))
                  ;; ntlm-smb-dohash
                  (while (< i 16) (setq bits (concat bits (bit i))) (setq i (1+ i)))
                  (while (< (length files) 5) (push (ask) files))
                  (while (and items (< (length (car items)) width)) (insert (pop items)))
                  (let ((data (encode-coding-string text 'raw-text)))
                    (while (< pos (length data)) (setq pos (read-one data pos))))))
    (ert-info ((prin1-to-string form))
      (should-not (romacs-lint-cost-tests--hints form))))
  (dolist (form '(;; A throw caught inside the loop goes on to the next turn.
                  (while more (catch 'next (throw 'next (buffer-substring start (point)))))
                  (while more (ignore-errors (error "At %s" (buffer-substring start (point)))))
                  (cl-loop with text = "" for x in xs do (setq text (concat text x)))
                  ;; The count may stand still.
                  (while (< i 16) (setq bits (concat bits (bit i))) (when more (setq i (1+ i))))
                  (dolist (x xs) (dolist (k '(:a :b)) (setq text (concat text (plist-get x k)))))))
    (ert-info ((prin1-to-string form))
      (should (= 1 (length (romacs-lint-cost-tests--hints form)))))))

(provide 'romacs-lint-cost-tests)
;;; romacs-lint-cost-tests.el ends here
