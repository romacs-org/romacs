;;; romacs-lint-idioms-tests.el --- Romacs package guidance -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-lint-snippet)
(require 'romacs-lint-complexity)

(defun romacs-lint-idioms-tests--rules (code &optional context)
  "Collect rule names for CODE with optional CONTEXT sources."
  (mapcar (lambda (item) (plist-get item :rule))
          (plist-get (romacs-lint-sources (list (cons nil code)) context) :findings)))

(ert-deftest romacs-lint-idioms-thread-guards ()
  (dolist (code '("(if main-thread (list host port (current-thread)) (cons host port))"
                  "(when (featurep 'threads) (make-thread #'ignore))"
                  "(unless (not main-thread) (thread-join job))"))
    (should-not (romacs-lint-idioms-tests--rules code)))
  (dolist (code '("(when (boundp 'main-thread) (make-thread #'ignore))"
                  "(defun pkg-dispatch (main-thread) (when main-thread (make-thread #'ignore)))"
                  "(let ((main-thread t)) (when main-thread (make-thread #'ignore)))"
                  "(unless (featurep 'threads) (make-thread #'ignore))"
                  "(if main-thread (current-thread) (current-thread))"
                  "(when main-thread (misspelled-worker))"))
    (should (romacs-lint-idioms-tests--rules code))))

;; A wrong answer here would have a live branch deleted.
(ert-deftest romacs-lint-idioms-settled-guard ()
  "A test of which Emacs this is gets its answer only while none can change it."
  (cl-flet ((answers (code)
              (cl-loop for item across (plist-get (romacs-lint-code code) :findings)
                       when (equal (plist-get item :rule) "settled-guard")
                       collect (and (string-match "always \\(true\\|false\\) .*; fix: drop" (plist-get item :message))
                                    (match-string 1 (plist-get item :message))))))
    (let ((now emacs-major-version))
      (pcase-dolist (`(,code . ,answer)
                     `(("(if (featurep 'xemacs) (setq a 1))" . "false")
                       ("(when (fboundp 'process-list) (process-list))" . "true")
                       ("(when (boundp 'timer-list) timer-list)" . "true")
                       (,(format "(when (< emacs-major-version %d) (print 1))" now) . "false")
                       (,(format "(when (>= emacs-major-version %d) (print 1))" now) . "true")
                       (,(format "(when (<= %d emacs-major-version) (print 1))" now) . "true")
                       (,(format "(when (> emacs-major-version %d) (print 1))" (1- now)) . "true")
                       (,(format "(when (= emacs-major-version %d) (print 1))" (1- now)) . "false")))
        (ert-info (code) (should (equal (answers code) (list answer)))))
      (dolist (code `("(when (featurep 'org) (print 1))"
                      "(when (fboundp 'no-such-function) (print 1))"
                      ;; Lisp a later file defines, and a primitive an older host lacks.
                      "(when (fboundp 'org-mode) (org-mode))"
                      "(when (boundp 'org-directory) (print 1))"
                      "(when (boundp 'mode-line-modes) (print 1))"
                      "(when (fboundp 'romacs--subr-effect) (print 1))"
                      "(when (fboundp 'thaw) (print 1))"
                      "(defun fboundp (x) x) (when (fboundp 'process-list) (print 1))"
                      ,(format "(when (< emacs-major-version %d) (print 1))" (1+ now))
                      ,(format "(when (<= emacs-major-version %d) (print 1))" now)
                      ,(format "(when (> emacs-major-version %d) (print 1))" now)
                      ,(format "(when (= emacs-major-version %d) (print 1))" now)))
        (ert-info (code) (should-not (answers code)))))))

(ert-deftest romacs-lint-idioms-term ()
  (should (member "retired-term" (romacs-lint-idioms-tests--rules "(require 'term)")))
  (dolist (code '("(require 'term nil t)" "(require 'term/xterm)"
                  "(when (featurep 'term) (require 'term))"
                  "'(require 'term)" "(require 'term \"vendor-term\")"))
    (should-not (member "retired-term" (romacs-lint-idioms-tests--rules code))))
  (should-not (member "retired-term"
                      (romacs-lint-idioms-tests--rules
                       "(require 'term)" '(("vendor.el" . "(provide 'term)"))))))

(ert-deftest romacs-lint-idioms-json ()
  (dolist (pair '(("json-insert" . "(with-temp-buffer (insert (json-serialize obj :null-object nil)))")
                  ("json-parse-buffer" . "(json-parse-string
                     (with-temp-buffer (insert-file-contents file) (buffer-string))
                     :object-type 'alist)")))
    (let ((rule (car pair)) (code (cdr pair)))
      (should (member rule (romacs-lint-idioms-tests--rules code)))
      (should (member rule (romacs-lint-idioms-tests--rules (concat "(ignore-errors " code ")"))))
      (should-not (member rule (romacs-lint-idioms-tests--rules
                                (concat "(defmacro ignore-errors (&rest body) nil) (ignore-errors " code ")"))))
      (should-not (member rule (romacs-lint-idioms-tests--rules (concat "'" code))))
      (should (string-match-p
               (regexp-quote rule)
               (caddar (romacs-lint-modules-source-findings (list (cons 1 (read code)))))))))
  (dolist (code '("(with-temp-buffer (set-buffer-multibyte nil) (insert (json-serialize obj)))"
                  "(with-temp-buffer (insert (decode-coding-string (json-serialize x) 'utf-8)))"
                  "(with-temp-buffer (json-insert x))"
                  "(defun json-serialize (x) x) (with-temp-buffer (insert (json-serialize x)))"
                  "(json-parse-string (with-temp-buffer (insert-file-contents f)
                     (delete-char 1) (buffer-string)))"))
    (let ((rules (romacs-lint-idioms-tests--rules code)))
      (should-not (member "json-insert" rules))
      (should-not (member "json-parse-buffer" rules)))))

(ert-deftest romacs-lint-idioms-complexity ()
  (dolist (code '("(dotimes (i n) (setq xs (append xs (list i))))"
                  "(dolist (x xs) (setq ys (nconc ys (list x))))"
                  "(dolist (x xs) (nconc ys (list x)))"
                  "(while (< i n) (nth i xs) (setq i (1+ i)))"
                  "(cl-loop for i below n collect (elt xs i))"
                  "(while (< i (length xs)) (cl-incf i))"
                  "(cl-loop while (length xs) do (pop xs))"
                  "(dolist (x xs) (setq s (concat s x)))"
                  "(dolist (x xs) (unless (member x seen) (push x seen)))"
                  "(while xs (assoc k table) (setq table (cons (pop xs) table)))"
                  "(while more (buffer-substring (point-min) (point)))"
                  "(while more (buffer-substring-no-properties start end))"
                  "(while (looking-back re nil) (backward-char))"))
    (ert-info (code)
      (should (= 1 (cl-count "complexity" (romacs-lint-idioms-tests--rules code) :test #'equal)))
      (should (string-prefix-p "[complexity]"
                              (caddar (romacs-lint-modules-source-findings
                                       (list (cons 1 (read code))))))))))

(ert-deftest romacs-lint-idioms-complexity-controls ()
  (dolist (code '("'(while more (setq s (concat s x)))"
                  "(dotimes (i (length xs)) (nth 1 xs) (elt [a b] i))"
                  "(while xs (member x fixed) (push x seen) (assoc x other))"
                  "(while xs (setq xs (append (list x) xs)))"
                  "(dolist (x xs) (let ((s x)) (setq s (concat s suffix))))"
                  "(dotimes (i n) (let ((i 0)) (nth i xs)))"
                  "(dolist (x xs) (let ((next (list x))) (nconc tail next) (setq tail next)))"
                  "(while more (looking-back re (line-beginning-position)))"
                  "(while more (buffer-substring (point) (1+ (point))))"
                  "(while more (let ((start (point))) (forward-line) (buffer-substring start (point))))"))
    (ert-info (code)
      (should-not (member "complexity" (romacs-lint-idioms-tests--rules code))))))

(ert-deftest romacs-lint-idioms-loop-costs ()
  (dolist (code '("(while xs (take (min n (length xs)) xs) (setq xs (nthcdr n xs)))"
                  "(dolist (x xs) (when (< (length seen) limit) (push x seen)))"
                  "(dolist (x xs) (cl-pushnew x seen :test #'equal))"
                  "(dolist (x xs) (add-to-list 'seen x))"
                  "(dotimes (i n) (dolist (x xs) (nth i rows)))"
                  "(dotimes (i n) (dolist (x (nth i rows)) (print x)))"
                  "(while more (dolist (x xs) (elt rows i)) (cl-incf i))"
                  "(dotimes (i n) (dotimes (j m) (nth j rows)))"
                  "(while more (push (buffer-substring at next) parts) (setq at (1+ at)))"))
    (ert-info (code)
      (should (= 1 (cl-count "complexity" (romacs-lint-idioms-tests--rules code) :test #'equal)))
      (should (string-match-p "; fix: " (caddar (romacs-lint-modules-source-findings
                                                (list (cons 1 (read code))))))))))

(ert-deftest romacs-lint-idioms-loop-cost-controls ()
  (dolist (code '("(while (< i (length [1 2])) (cl-incf i))"
                  "(while (< i (length \"abc\")) (cl-incf i))"
                  "(while (< i (length runs)) (aref runs i) (cl-incf i))"
                  "(while (< i (length text)) (string-match re text i) (cl-incf i))"
                  "(while (< i (length s)) (substring s i) (cl-incf i))"
                  "(while more (push (buffer-substring-no-properties at next) parts) (setq at next))"
                  "(while more (buffer-substring at next) (setq at next))"
                  "(dolist (x xs) (length (car x)))"
                  "(dolist (x '(a b c)) (cl-pushnew x vars))"
                  "(dolist (x '(a b)) (add-to-list 'modes x))"
                  "(while more (when (null buf) (setq buf (fetch)) (length buf)) (pop buf))"
                  "(while (< i (length s)) (get-text-property i 'face s) (cl-incf i))"
                  "(dotimes (i n) (dolist (i rows) (nth i xs)))"
                  "(dotimes (i n) (cl-loop with i = 0 for x in xs do (nth i rows)))"
                  "(while more (push (buffer-substring at (point)) parts) (setq at (point)))"
                  "(dotimes (i n) (let ((i 0)) (while more (nth i rows))))"
                  "(dolist (x xs) (let (seen) (cl-pushnew x seen)))"
                  "(defun cl-pushnew (a b) nil) (dolist (x xs) (cl-pushnew x seen))"))
    (ert-info (code)
      (should-not (member "complexity" (romacs-lint-idioms-tests--rules code))))))

(ert-deftest romacs-lint-idioms-loop-advice ()
  (pcase-dolist
      (`(,form ,operation ,fix)
       '(((while xs (take (min n (length xs)) xs) (setq xs (nthcdr n xs))) length "remaining count")
         ((dolist (x xs) (push x seen) (length seen)) length "maintain a count")
         ((dolist (x xs) (cl-pushnew x seen)) cl-pushnew "hash table")
         ((dotimes (i size) (dolist (row rows) (nth i row))) nth "vector")))
    (let (hints)
      (romacs-lint-complexity-check
       form (make-hash-table :test #'eq)
       (lambda (rule level op message)
         (should (equal (list rule level op) (list "complexity" "hint" operation)))
         (push message hints)))
      (should (= (length hints) 1))
      (should (string-match-p fix (car hints))))))

(provide 'romacs-lint-idioms-tests)
;;; romacs-lint-idioms-tests.el ends here
