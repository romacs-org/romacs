;;; romacs-lint-reach-tests.el --- Expensive work behind hooks and loops  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Shapes the 2026-12-22 review of the Lisp tree found by hand, each named by
;; the function it came from, and beside them the ways such work is put off.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-lint)
(require 'romacs-lint-snippet)

(defun romacs-lint-reach-tests--findings (&rest forms)
  "The findings for FORMS as one file, each \"[RULE] TEXT\"."
  (mapcar #'caddr (romacs-lint-reach-findings (mapcar (lambda (form) (cons 1 form)) forms))))

(defun romacs-lint-reach-tests--one (rule &rest forms)
  "The text of the single finding for FORMS, which RULE gives."
  (let ((found (apply #'romacs-lint-reach-tests--findings forms)))
    (should (= 1 (length found)))
    (should (string-prefix-p (format "[%s] " rule) (car found)))
    (car found)))

(ert-deftest romacs-lint-reach-names-the-way ()
  "A finding gives when it runs, the calls on the way, the cost and a fix."
  (let ((text (romacs-lint-reach-tests--one
               "hot-path"
               '(defun demo-look () (demo--read))
               '(defun demo--read () (when demo-on (call-process "git" nil t)))
               '(add-hook 'post-command-hook #'demo-look))))
    (should (string-search "after every command, `demo-look' calls `demo--read' reaches `call-process'" text))
    (should (string-search "; fix: " text))))

(ert-deftest romacs-lint-reach-whole-buffer-on-a-hook ()
  "Unbounded walks and whole-buffer parses count on a hook."
  (dolist (work '(;; romacs-org-table--block-bounds-at
                  (while (and (zerop (forward-line 1)) (looking-at-p "|")) (setq end (point)))
                  (overlays-in (point-min) (point-max))
                  (syntax-ppss (point-max))
                  (font-lock-ensure)
                  (font-lock-ensure (point-min) (point-max))))
    (ert-info ((prin1-to-string work))
      (romacs-lint-reach-tests--one "hot-path" `(defun demo (&rest _) ,work)
                                    '(defun demo-setup () (add-hook 'after-change-functions #'demo nil t)))))
  (dolist (work '((while (and (< (point) end) (looking-at-p "|")) (forward-line 1))
                  (overlays-in beg end)
                  (font-lock-ensure beg end)
                  (with-temp-buffer (insert text) (font-lock-ensure))
                  (save-restriction (narrow-to-region beg end) (font-lock-ensure))))
    (ert-info ((prin1-to-string work))
      (should-not (romacs-lint-reach-tests--findings
                   `(defun demo (beg end &rest _) ,work) '(add-hook 'after-change-functions #'demo))))))

(ert-deftest romacs-lint-reach-entries ()
  "Filters, repeating timers and mode hooks are entries; lambdas count too."
  (dolist (entry '((set-process-filter proc #'demo)
                   (make-process :name "x" :command '("x") :filter #'demo)
                   (run-with-timer 60 60 #'demo)
                   (run-with-idle-timer 5 t 'demo)
                   (jit-lock-register #'demo)
                   (add-hook 'window-scroll-functions (lambda (&rest _) (demo)))
                   (add-hook 'pre-redisplay-functions (apply-partially #'demo 1))))
    (ert-info ((prin1-to-string entry))
      (romacs-lint-reach-tests--one "hot-path" '(defun demo (&rest _) (write-region text nil file)) entry))))

(ert-deftest romacs-lint-reach-deferred ()
  "Work put off to a one-shot timer, a sentinel or a worker is not reached."
  (dolist (body '((run-with-idle-timer 0.5 nil #'demo-work)
                  (run-with-timer 0 nil (lambda () (demo-work)))
                  (make-process :name "x" :command '("x") :sentinel (lambda (&rest _) (demo-work)))
                  (isolate-spawn (lambda () (demo-work)))
                  (call-process "x" nil 0)
                  (call-process-region 1 2 "x" nil 0)
                  (shell-command "x &")
                  (insert-text-button "x" 'action (lambda (_) (demo-work)))
                  '(demo-work)))
    (ert-info ((prin1-to-string body))
      (should-not (romacs-lint-reach-tests--findings
                   '(defun demo-work () (process-lines "git" "status"))
                   `(defun demo (&rest _) ,body) '(add-hook 'post-command-hook #'demo)))))
  ;; org-add-log-note runs once.
  (should-not (romacs-lint-reach-tests--findings
               '(defun demo () (when ready (remove-hook 'post-command-hook 'demo) (process-lines "git")))
               '(add-hook 'post-command-hook 'demo)))
  (should-not (romacs-lint-reach-tests--findings
               '(defun demo () (remove-hook 'post-command-hook #'demo) (process-lines "git"))
               '(add-hook 'post-command-hook #'demo)))
  ;; What decides runs each time, and a hook left and taken again is not left.
  (dolist (body '((when (string-search "ready" (shell-command-to-string "status"))
                    (remove-hook 'post-command-hook #'demo) (process-lines "git"))
                  (when-let* ((it (process-lines "status"))) (remove-hook 'post-command-hook #'demo) it)
                  (progn (remove-hook 'post-command-hook #'other) (process-lines "git"))))
    (ert-info ((prin1-to-string body))
      (should (string-search "after every command, `demo' reaches"
                             (romacs-lint-reach-tests--one "hot-path" `(defun demo () ,body) '(add-hook 'post-command-hook #'demo))))))
  (dolist (forms '(((remove-hook 'post-command-hook #'other) (process-lines "git"))
                   ((remove-hook 'post-command-hook #'demo) (process-lines "git") (add-hook 'post-command-hook #'demo))))
    (romacs-lint-reach-tests--one "hot-path" `(defun demo () ,@forms) '(add-hook 'post-command-hook #'demo)))
  ;; These run again and again.
  (romacs-lint-reach-tests--one "hot-path" '(defun demo () (process-lines "git") (unless live (remove-hook 'post-command-hook #'demo)))
                                '(add-hook 'post-command-hook #'demo))
  (dolist (body '((progn (when dead (remove-hook 'post-command-hook #'demo)) (process-lines "git"))
                  (if dead (remove-hook 'post-command-hook #'demo) (process-lines "git"))
                  (progn (remove-hook 'kill-buffer-hook #'demo) (process-lines "git"))))
    (romacs-lint-reach-tests--one "hot-path" `(defun demo () ,body) '(add-hook 'post-command-hook #'demo)))
  (romacs-lint-reach-tests--one "hot-path" '(defun demo () (remove-hook 'kill-buffer-hook #'demo) (process-lines "git"))
                                '(add-hook 'post-command-hook #'demo)))

(ert-deftest romacs-lint-reach-inside-forms ()
  "Work inside clauses, handlers, bindings and local functions is seen once."
  (dolist (body '((cond (demo-on (work)) (t nil))
                  (cond ((work) nil))
                  (pcase x ('a (work)))
                  (cl-case x (a (work)))
                  (condition-case nil (work) (error nil))
                  (condition-case nil (ignore) (error (work)))
                  (let ((x (work))) x)
                  (when-let* ((x (work))) x)
                  (pcase-let ((`(,a) (work))) a)
                  (dolist (x (work)) (ignore x))
                  (cl-flet ((local () (work))) (local))
                  (pcase (work) (1 2))
                  (cl-destructuring-bind (a) (work) a)
                  (while-let ((x (work))) x)
                  (named-let loop ((x (work))) x)
                  (mapc (pcase-lambda (`(,x)) (work)) '((1)))
                  (cl-loop for x in (work) collect x)
                  (mapc (lambda (x) (work)) '(1))
                  (unwind-protect (work) nil)))
    (ert-info ((prin1-to-string body))
      (romacs-lint-reach-tests--one "hot-path" '(defun work () (directory-files "d")) `(defun demo () ,body)
                                    '(add-hook 'post-command-hook #'demo)))))

(ert-deftest romacs-lint-reach-no-invented-calls ()
  "Names in binding, clause and pattern position are not calls."
  (dolist (body '((cond (work 1))
                  (dolist (work xs) (ignore work))
                  (let ((work 1)) work)
                  (pcase x ((work a) 1))
                  (cl-case x ((work other) 1))
                  (condition-case work (ignore) (error nil))
                  (condition-case nil (ignore) (work nil))
                  (cl-flet ((work () nil)) nil)
                  (letrec ((work 1)) work)
                  (dlet ((work 1)) work)
                  (while-let ((work x)) work)
                  (cl-destructuring-bind (work x) y x)
                  (seq-let (work x) y x)
                  (with-slots (work x) y x)
                  (cl-loop for (work x) in y collect x)
                  (cl-loop for a in y and (work x) in z with (work b) = 1 collect x)
                  (cl-multiple-value-bind (work x) y x)
                  (named-let loop ((work 1)) work)
                  (cl-flet ((other (&optional (work 1)) nil)) (other))
                  (setq-local demo-function (lambda () (work)))
                  (setq demo-function (lambda () (work)))
                  (buttonize "x" (lambda (_) (work)))
                  (widget-create 'link :notify (lambda (&rest _) (work)))
                  (url-retrieve "x" (lambda (_) (work)))
                  (local-set-key "x" (lambda () (work)))
                  (global-set-key "x" (lambda () (work)))
                  (keymap-set map "x" (lambda () (work)))
                  (define-key map "x" (lambda () (work)))
                  (propertize "x" 'help-echo (lambda (&rest _) (work)))
                  (mapc (pcase-lambda (`(work ,x)) x) y)
                  (condition-case nil (with-temp-buffer (font-lock-ensure)) (error nil))
                  (condition-case nil (run-with-timer 0 nil #'work) (error nil))
                  `(work ,x)))
    (ert-info ((prin1-to-string body))
      (should-not (romacs-lint-reach-tests--findings
                   '(defun work () (sleep-for 1)) `(defun demo () ,body) '(add-hook 'post-command-hook #'demo))))))

(ert-deftest romacs-lint-reach-definitions ()
  "Methods and modes are functions too, and odd forms do no harm."
  (dolist (definition '((cl-defmethod demo ((x integer)) (sleep-for x))
                        (cl-defmethod demo :before ((x integer)) (sleep-for x))
                        (define-minor-mode demo "D." :global t (sleep-for 1))
                        (cl-defun demo (&key x) (sleep-for x))))
    (ert-info ((prin1-to-string definition))
      (romacs-lint-reach-tests--one "hot-path" definition '(add-hook 'post-command-hook #'demo))))
  (should-not (romacs-lint-reach-tests--findings
               '(add-hook '(a b) #'demo) '(add-hook hook #'demo) '(add-hook) '(defun) '(cond . x) '(let x) '(x . y) 7 '(dolist x)))
  ;; Every method of a generic counts.
  (dolist (order '(identity reverse))
    (apply #'romacs-lint-reach-tests--one "hot-path" '(add-hook 'post-command-hook #'demo)
           (funcall order '((cl-defmethod demo ((x integer)) (sleep-for x)) (cl-defmethod demo ((x string)) x)))))
  (dolist (body '((condition-case nil (ignore) (error . t)) (pcase x ('a . foo)) (cl-case x (a . b)) #'[a] (function)
                  (cl-flet ((a . b) c) 1) (let ((a . b)) 1) (cond (a . b)) (when . x) (when a . x) (cl-loop for) (cl-loop . x)
                  (dolist) (mapc) (mapc (lambda (x) . 7) y) (add-hook 'post-command-hook (lambda . x)) (add-hook) (put 'x 'romacs-lint-cost) (make-process :filter) (remove-hook 'post-command-hook)))
    (ert-info ((prin1-to-string body))
      (should-not (romacs-lint-reach-tests--findings `(defun demo () ,body) '(add-hook 'post-command-hook #'demo) body))))
  ;; A long list literal is no deep one.
  (should-not (romacs-lint-reach-tests--findings `(defun demo () (list ,@(make-list 9000 1))) '(add-hook 'post-command-hook #'demo))))

(ert-deftest romacs-lint-reach-per-item ()
  "A process for each item, and the whole state saved for each, are reported."
  (let ((save '(defun demo-save () (with-temp-file demo-file (prin1 demo-all)))))
    (romacs-lint-reach-tests--one "per-item" '(defun demo-state (file) (process-lines "git" file))
                                  '(defun demo (files) (mapcar #'demo-state files)))
    ;; project-forget-zombie-projects
    (romacs-lint-reach-tests--one "per-item" save '(defun demo-forget (x) (delq x demo-all) (demo-save))
                                  '(defun demo (xs) (dolist (x xs) (demo-forget x))))
    (should-not (romacs-lint-reach-tests--findings
                 save '(defun demo (xs) (dolist (x xs) (delq x demo-all)) (demo-save))))
    ;; The save is found behind a write of the item's own.
    (romacs-lint-reach-tests--one "per-item" save '(defun demo-put (x) (write-region x nil (car x)))
                                  '(defun demo (xs) (dolist (x xs) (demo-put x) (demo-save))))
    ;; romacs--do-auto-save: the buffer is the item.
    (should-not (romacs-lint-reach-tests--findings
                 '(defun demo-save () (write-region nil nil buffer-file-name))
                 '(defun demo (xs) (dolist (x xs) (with-current-buffer x (demo-save))))))
    (should-not (romacs-lint-reach-tests--findings
                 '(defun demo-save () (write-region nil nil buffer-file-name))
                 '(defun demo-visit (x) (with-current-buffer x (demo-save)))
                 '(defun demo (xs) (dolist (x xs) (demo-visit x)))))
    ;; The index is one file, whatever buffer is current.
    (romacs-lint-reach-tests--one "per-item" '(defun demo-index () (with-temp-file demo-file (insert "x")))
                                  '(defun demo-visit (x) (with-current-buffer x (demo-index)))
                                  '(defun demo (xs) (dolist (x xs) (demo-visit x))))
    (should-not (romacs-lint-reach-tests--findings
                 '(defun demo-index () (with-temp-file demo-file (insert "x")))
                 '(defun demo (xs) (dolist (x xs) (with-current-buffer x (demo-index))))))
    (should-not (romacs-lint-reach-tests--findings
                 save '(defun demo (xs) (cl-loop for x in xs collect x finally (demo-save)))))
    ;; A file for each item is what a tangle or an export is for.
    (should-not (romacs-lint-reach-tests--findings
                 '(defun demo-put (x) (write-region x nil (car x)))
                 '(defun demo (xs) (dolist (x xs) (demo-put x)))))
    (romacs-lint-reach-tests--one "per-item" '(defun demo (xs) (mapc (pcase-lambda (`(,x . ,_)) (process-lines x)) xs)))
    ;; Waiting for an answer for each item adds the waits up.
    (romacs-lint-reach-tests--one "per-item" '(defun demo (xs) (dolist (x xs) (sleep-for x))))
    (dolist (visit '(set-buffer with-selected-window))
      (should-not (romacs-lint-reach-tests--findings
                   '(defun demo-save () (write-region nil nil buffer-file-name))
                   `(defun demo (xs) (dolist (x xs) (,visit x) (demo-save))))))
    ;; A list written out is short.
    (should-not (romacs-lint-reach-tests--findings '(defun demo () (dolist (x '("a" "b")) (process-lines x)))))
    ;; Two functions with the same fault are two findings; one with it twice is one.
    (should (= 2 (length (romacs-lint-reach-tests--findings
                          '(defun demo-a (xs) (dolist (x xs) (process-lines x)) (dolist (x xs) (process-lines x)))
                          '(defun demo-b (xs) (dolist (x xs) (process-lines x)))))))
    ;; The collection is read once.
    (should-not (romacs-lint-reach-tests--findings
                 '(defun demo () (cl-loop for x in (process-lines "git") collect (car x)))))
    (should-not (romacs-lint-reach-tests--findings
                 '(defun demo () (dolist (x (process-lines "git")) (print x)))))))

(ert-deftest romacs-lint-reach-declared ()
  "An owner's declarations carry a cost and a hot hook to its callers."
  (unwind-protect
      (progn
        (put 'demo-owner-call 'romacs-lint-cost '(wait . "waits for the helper"))
        (put 'demo-owner-functions 'romacs-lint-hot "on every event")
        (should (string-search "on every event, `demo' reaches `demo-owner-call' waits for the helper"
                               (romacs-lint-reach-tests--one
                                "hot-path" '(defun demo (_) (demo-owner-call)) '(add-hook 'demo-owner-functions #'demo)))))
    (setplist 'demo-owner-call nil)
    (setplist 'demo-owner-functions nil))
  (should (eq 'process (car (get 'vc-refresh-state 'romacs-lint-cost))))
  ;; The file that declares them is held to them too, loaded or not.
  (romacs-lint-reach-tests--one "hot-path" '(put 'demo-call 'romacs-lint-cost '(wait . "waits"))
                                '(put 'demo-functions 'romacs-lint-hot "on every event")
                                '(defun demo-call () (demo-primitive)) '(add-hook 'demo-functions #'demo-call))
  (should-not (get 'demo-call 'romacs-lint-cost))
  ;; One in the wrong shape is reported, not used, wherever it is.
  (dolist (cost '("waits" (wait "waits") (slow . "waits") 7))
    (should (string-search "`romacs-lint-cost' of `demo-call' is not read"
                           (romacs-lint-reach-tests--one
                            "cost-declaration" `(put 'demo-call 'romacs-lint-cost ',cost)
                            '(defun demo () (demo-call)) '(add-hook 'post-command-hook #'demo)))))
  (dolist (when '(t 7 '(a)))
    (should (string-search "`romacs-lint-hot' of `demo-functions' is not read"
                           (romacs-lint-reach-tests--one "cost-declaration" `(put 'demo-functions 'romacs-lint-hot ,when)))))
  (unwind-protect
      (progn (put 'demo-call 'romacs-lint-cost "waits")
             (should-not (romacs-lint-reach-tests--findings '(defun demo () (demo-call)) '(add-hook 'post-command-hook #'demo))))
    (setplist 'demo-call nil)))

(ert-deftest romacs-lint-reach-functions-kept-for-later ()
  "A function kept for later is judged where it stands, not where it is kept."
  (romacs-lint-reach-tests--one "hot-path" '(defun work () (sleep-for 1))
                                '(add-hook 'prog-mode-hook (lambda () (add-hook 'post-command-hook #'work nil t))))
  (romacs-lint-reach-tests--one "per-item" '(set-process-sentinel p (lambda (_ xs) (dolist (x xs) (process-lines x)))))
  (should-not (romacs-lint-reach-tests--findings
               '(defun demo (xs) (dolist (x xs) (insert-text-button x 'action (lambda (_) (process-lines x)))))))
  ;; Whole-buffer work on a timer is not on the way of a key.
  (should-not (romacs-lint-reach-tests--findings '(run-with-idle-timer 5 t (lambda () (font-lock-ensure))))))

(ert-deftest romacs-lint-reach-advice-fits-the-cost ()
  "A timer still blocks, so no wait is told to move to one."
  (cl-flet ((fix (work) (cadr (split-string (romacs-lint-reach-tests--one
                                             "hot-path" `(defun demo () ,work) '(add-hook 'post-command-hook #'demo))
                                            "; fix: "))))
    (should (string-search "without waiting" (fix '(process-lines "git"))))
    (should (string-search "without waiting" (fix '(sleep-for 1))))
    (should (string-search "nothing changed" (fix '(write-region nil nil "f"))))
    (should (string-search "nothing changed" (fix '(directory-files "d"))))
    (should (string-search "visible" (fix '(font-lock-ensure))))))

(ert-deftest romacs-lint-reach-shadowed-and-circular ()
  "A file's own definition of a costly name is judged by its body; loops end."
  (should-not (romacs-lint-reach-tests--findings
               '(defun call-process (&rest _) nil) '(defun demo () (call-process "x"))
               '(add-hook 'post-command-hook #'demo)))
  (romacs-lint-reach-tests--one "hot-path" '(defun demo () (demo-other)) '(defun demo-other () (demo) (sleep-for 1))
                                '(add-hook 'post-command-hook #'demo)))

(ert-deftest romacs-lint-reach-every-caller ()
  "The file lint and the draft lint both report it, at the entry's line."
  (let* ((code ";;; demo.el --- D  -*- lexical-binding: t -*-\n(defun demo-reach () (process-lines \"git\"))\n(add-hook 'post-command-hook #'demo-reach)\n")
         (file (make-temp-file "demo-reach" nil ".el" code)))
    (unwind-protect
        (let ((draft (cl-find "hot-path" (plist-get (romacs-lint-code code) :findings)
                              :key (lambda (item) (plist-get item :rule)) :test #'equal)))
          (should (= 3 (plist-get draft :line)))
          (should (equal "demo-reach" (plist-get draft :symbol)))
          (should (cl-find-if (lambda (finding) (and (= 3 (car finding)) (eq 'hint (cadr finding))
                                                     (string-prefix-p "[hot-path] " (caddr finding))))
                              (romacs-lint-file file))))
      (delete-file file))))

(provide 'romacs-lint-reach-tests)
;;; romacs-lint-reach-tests.el ends here
