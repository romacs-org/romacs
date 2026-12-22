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
  "Unbounded walks and whole-buffer reads count on a hook."
  (dolist (work '(;; romacs-org-table--block-bounds-at
                  (while (and (zerop (forward-line 1)) (looking-at-p "|")) (setq end (point)))
                  (overlays-in (point-min) (point-max))
                  (syntax-ppss (point-max))
                  (font-lock-ensure)
                  (buffer-string)
                  (buffer-substring-no-properties (point-min) (point-max))))
    (ert-info ((prin1-to-string work))
      (romacs-lint-reach-tests--one "hot-path" `(defun demo (&rest _) ,work)
                                    '(defun demo-setup () (add-hook 'after-change-functions #'demo nil t)))))
  (dolist (work '((while (and (< (point) end) (looking-at-p "|")) (forward-line 1))
                  (overlays-in beg end)
                  (buffer-substring-no-properties beg (point-max))
                  (with-temp-buffer (insert text) (buffer-string))
                  (save-restriction (narrow-to-region beg end) (buffer-string))))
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
                  '(demo-work)))
    (ert-info ((prin1-to-string body))
      (should-not (romacs-lint-reach-tests--findings
                   '(defun demo-work () (process-lines "git" "status"))
                   `(defun demo (&rest _) ,body) '(add-hook 'post-command-hook #'demo)))))
  ;; org-add-log-note runs once.
  (should-not (romacs-lint-reach-tests--findings
               '(defun demo () (remove-hook 'post-command-hook #'demo) (process-lines "git"))
               '(add-hook 'post-command-hook #'demo))))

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
    ;; A file for each item is what a tangle or an export is for.
    (should-not (romacs-lint-reach-tests--findings
                 '(defun demo-put (x) (write-region x nil (car x)))
                 '(defun demo (xs) (dolist (x xs) (demo-put x)))))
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
  (should (eq 'process (car (get 'vc-refresh-state 'romacs-lint-cost)))))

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
