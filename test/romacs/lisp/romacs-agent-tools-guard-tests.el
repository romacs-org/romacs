;;; romacs-agent-tools-guard-tests.el --- The summary boundary's guard, further -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; More reads under the guard of romacs-agent-tools-summary-tests: only
;; the owner lookup by id (`romacs-agent-tools--ask-owner') is exempt in
;; resolving a task, and the pools and a wake's rule read summaries.
;; Also what a refused or failed file edit leaves (romacs-agent-edit.el).

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-tools-summary-tests))
(require 'romacs-agent-edit)

(ert-deftest romacs-agent-tools-guard-a-read-in-the-resolver-trips ()
  ;; A record read in the resolver, outside its owner lookup, is caught.
  ;; Called by name: a compiled call of an accessor is inlined, and no
  ;; advice sees it.
  (romacs-agent-tools-summary-tests--with
    (let ((read (lambda (&rest _)
                  (funcall 'romacs-agent-title
                           (gethash (romacs-agent-tools-summary-tests--id 5) romacs-agent--sessions)))))
      (unwind-protect
          (progn
            (advice-add 'romacs-agent-tools--resolve :before read)
            (should-error (romacs-agent-tools-summary-tests--guard
                           (lambda () (romacs-agent-tools-summary-tests--status 5)))
                          :type 'ert-test-failed))
        (advice-remove 'romacs-agent-tools--resolve read)))))

(ert-deftest romacs-agent-tools-guard-pools-read-summaries ()
  (romacs-agent-tools-summary-tests--with
    (setf (romacs-agent-state (gethash (romacs-agent-tools-summary-tests--id 2) romacs-agent--sessions)) 'running)
    (romacs-agent--summary-stale (romacs-agent-tools-summary-tests--id 2))
    (let* ((pools (romacs-agent-tools-summary-tests--guard #'romacs-agent-tools--pools))
           (claude (cl-find "claude" pools :key (lambda (pool) (gethash "harness" pool)) :test #'equal))
           (account (aref (gethash "accounts" claude) 0)))
      (should (equal (gethash "providerInstanceId" account) "claude"))
      ;; At work on it: tasks 2 and 3, running, and 4, waiting on an approval.
      (should (= (gethash "live" account) 3)))))

(ert-deftest romacs-agent-tools-guard-a-wake-rule-reads-the-summary ()
  (romacs-agent-tools-summary-tests--with
    (let ((quiet (gethash (romacs-agent-tools-summary-tests--id 3) romacs-agent--sessions))
          (ends (gethash (romacs-agent-tools-summary-tests--id 2) romacs-agent--sessions)))
      (should-not (romacs-agent-tools-summary-tests--guard
                   (lambda () (romacs-agent-tools--wakes-p quiet '(1 "done" nil))) t))
      (should (romacs-agent-tools-summary-tests--guard
               (lambda () (romacs-agent-tools--wakes-p ends '(1 "done" nil))) t)))))

(ert-deftest romacs-agent-tools-guard-no-prompts-on-file-conflict ()
  (let* ((file (make-temp-file "agent-file-" nil ".txt" "old"))
         (buffer (find-file-noselect file))
         (name (buffer-name buffer))
         (edit (romacs-mcp--object "start" 1 "end" 1 "text" "new")))
    (unwind-protect
        (progn
          (with-temp-file file (insert "changed on disk"))
          (with-current-buffer buffer (set-visited-file-modtime '(1 0)))
          (dolist (call `(("romacs_visit" "path" ,file)
                          ("romacs_file_write" "path" ,file "text" "new" "save" t)
                          ("romacs_buffer_edit" "name" ,name "edits" [,edit])))
            (let* ((args (apply #'romacs-mcp--object (cdr call)))
                   (params (romacs-mcp--object "name" (car call) "arguments" args))
                   (reply (romacs-mcp--call params nil)))
              (should (eq t (gethash "isError" reply)))
              (let ((text (gethash "text" (aref (gethash "content" reply) 0))))
                (should (string-match-p (regexp-quote name) text))
                (should (string-match-p "disk.*buffer.*ask the user" text)))))
          (should (equal "old" (with-current-buffer buffer (buffer-string))))
          (should (equal "changed on disk" (with-temp-buffer (insert-file-contents file) (buffer-string)))))
      (kill-buffer buffer)
      (delete-file file))))

(ert-deftest romacs-agent-file-tools-go-on-without-a-question ()
  "No conflict, no refusal: a file gone, one reverted unasked, none asked about."
  (dolist (case '(gone revert unasked))
    (let* ((file (make-temp-file "agent-file-" nil ".txt" "old"))
           (buffer (find-file-noselect file))
           (revert-without-query (and (eq case 'revert) (list (regexp-quote (file-name-nondirectory file)))))
           (query-about-changed-file (not (eq case 'unasked)))
           (call (lambda (tool &rest args)
                   (gethash "isError" (romacs-mcp--call
                                       (romacs-mcp--object "name" tool "arguments" (apply #'romacs-mcp--object "path" file args))
                                       nil)))))
      (unwind-protect
          (progn
            (if (eq case 'gone) (delete-file file)
              (with-temp-file file (insert "other"))
              (with-current-buffer buffer (set-visited-file-modtime '(1 0))))
            (should-not (eq t (funcall call "romacs_visit")))
            (should (equal (with-current-buffer buffer (buffer-string)) (if (eq case 'revert) "other" "old")))
            ;; Text on disk that the buffer never showed is still not replaced.
            (should (eq (eq t (funcall call "romacs_file_write" "text" "new\n" "save" t)) (eq case 'unasked)))
            (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                           (if (eq case 'unasked) "other" "new\n"))))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)
        (delete-file file)))))

(ert-deftest romacs-agent-file-write-refuses-without-leaving-an-edit ()
  (dolist (stage '(newline before dirty after after-edit after-stamp))
    (let* ((file (make-temp-file "agent-write-" nil ".txt" "old\n"))
           (buffer (progn (set-file-times file 1000) (find-file-noselect file)))
           (written (memq stage '(before after after-edit after-stamp)))
           (args (romacs-mcp--object "path" file "text" "replacement" "save" t))
           (params (romacs-mcp--object "name" "romacs_file_write" "arguments" args)))
      (unwind-protect
          (with-current-buffer buffer
            (setq-local require-final-newline (if (eq stage 'newline) 'ask nil))
            (when (eq stage 'dirty) (insert "draft"))
            (when-let* ((hook (pcase stage
                                ('before 'before-save-hook)
                                ('dirty 'write-contents-functions)
                                ((or 'after 'after-edit 'after-stamp) 'after-save-hook))))
              (add-hook hook (lambda ()
                               (when (eq stage 'after-edit) (goto-char (point-max)) (insert "!"))
                               (when (eq stage 'after-stamp)
                                 (set-file-times file 1000)
                                 (set-visited-file-modtime))
                               (y-or-n-p "Confirm? ")) nil t))
            (let* ((old (buffer-string)) (modified (buffer-modified-p)) (lock (file-locked-p file))
                   (debug-on-error nil)
                   (reply (romacs-mcp--call params nil)))
              ;; Only before-save-hook demotes the question and proceeds.
              (should (eq (if (eq stage 'before) :false t) (gethash "isError" reply)))
              (when (memq stage '(after after-edit after-stamp))
                (should (string-match-p "was written" (gethash "text" (aref (gethash "content" reply) 0)))))
              (should (equal (buffer-string)
                             (cond ((eq stage 'after-edit) "replacement!") (written "replacement") (t old))))
              (should (eq (buffer-modified-p) (if written (eq stage 'after-edit) modified)))
              (unless written (should (equal lock (file-locked-p file))))
              (should (equal (if written "replacement" "old\n")
                             (with-temp-buffer (insert-file-contents file) (buffer-string))))))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)
        (delete-file file)))))

(ert-deftest romacs-agent-file-write-checks-both-sides-of-backup ()
  (let* ((file (make-temp-file "agent-conflict-" nil ".txt" "old"))
         (buffer (find-file-noselect file))
         (dir (make-temp-file "agent-backup-" t))
         (args (romacs-mcp--object "name" (buffer-name buffer) "edits"
                                   (vector (romacs-mcp--object "start" 1 "end" 1 "text" "new"))))
         (params (romacs-mcp--object "name" "romacs_buffer_edit" "arguments" args))
         (modes (symbol-function 'set-file-modes)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () "caller"))
                  ((symbol-function 'romacs-agent-tools--dir) (lambda (_) dir))
                  ((symbol-function 'set-file-modes)
                   (lambda (path &rest rest)
                     (when (string-suffix-p ".pre" path)
                       (with-current-buffer buffer (set-visited-file-modtime '(1 0))))
                     (apply modes path rest))))
          (with-current-buffer buffer
            (set-visited-file-modtime '(1 0))
            (should (eq t (gethash "isError" (romacs-mcp--call params nil))))
            (should-not (file-exists-p (expand-file-name "pre-images" dir)))
            (set-visited-file-modtime)
            (should (eq t (gethash "isError" (romacs-mcp--call params nil))))
            (should (file-directory-p (expand-file-name "pre-images" dir)))
            (should (equal "old" (buffer-string)))))
      (kill-buffer buffer)
      (delete-directory dir t)
      (delete-file file))))

(provide 'romacs-agent-tools-guard-tests)
;;; romacs-agent-tools-guard-tests.el ends here
