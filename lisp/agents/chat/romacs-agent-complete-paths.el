;;; romacs-agent-complete-paths.el --- Draft references to files and buffers  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Keep file discovery off the input path.  Live buffers take precedence
;; over disk, and accepting a live reference leaves its target in the draft.

;;; Code:

(require 'romacs-agent-core)
(require 'seq)
(require 'subr-x)

(declare-function romacs-agent-complete-flex "romacs-agent-complete" (query table))
(declare-function romacs-agent-complete-refresh "romacs-agent-complete" ())
(declare-function project-current "project" (&optional maybe-prompt directory))
(declare-function project-files "project" (project &optional dirs))
(defvar project-files-relative-names)
(defvar romacs-agent-composer--chat)

(defun romacs-agent-complete-paths--index (dir &optional prefix)
  "Collect paths under DIR in a worker, using PREFIX outside projects."
  (let* ((default-directory dir)
         (project-files-relative-names t)
         (project (project-current nil dir))
         (folder (if prefix (expand-file-name prefix dir) dir))
         (files (cond (project (project-files project (list dir)))
                      ((and (string-prefix-p dir folder) (file-directory-p folder))
                       (directory-files folder t directory-files-no-dot-files-regexp))))
         (seen (make-hash-table :test #'equal))
         paths)
    (dolist (file files)
      (unless (string-match-p "[[:cntrl:]]" file)
        (let ((name (if (file-name-absolute-p file) (file-relative-name file dir) file)))
          (when (and (not project) (file-directory-p file))
            (setq name (file-name-as-directory name)))
          (while (and name (not (gethash name seen)))
            (puthash name t seen)
            (push name paths)
            (setq name (file-name-directory (directory-file-name name)))))))
    (cons (if project 'project prefix) (nreverse paths))))

(defvar-local romacs-agent-complete-paths--cache nil
  "Current composer index as (DIRECTORY STARTED . PATHS).")

(defvar-local romacs-agent-complete-paths--pending nil)

(defvar-local romacs-agent-complete-paths--scope nil
  "Current index scope, either project or the requested subdirectory.")

(defun romacs-agent-complete-paths--files (dir &optional prefix)
  "Request an index for DIR and PREFIX when needed and return available paths."
  (unless (and (equal dir (car romacs-agent-complete-paths--cache))
               (or (eq romacs-agent-complete-paths--scope 'project)
                   (equal prefix romacs-agent-complete-paths--scope))
               (< (- (float-time) (cadr romacs-agent-complete-paths--cache)) 60))
    (let* ((buffer (current-buffer))
           (prior (and (equal dir (car romacs-agent-complete-paths--cache))
                       (cddr romacs-agent-complete-paths--cache)))
           (cache (setq romacs-agent-complete-paths--cache (cons dir (cons (float-time) prior)))))
      (setq romacs-agent-complete-paths--scope prefix)
      (when (fboundp 'isolate-spawn)
        (setq romacs-agent-complete-paths--pending t)
        (condition-case err
            (isolate-on-done
             (isolate-spawn 'romacs-agent-complete-paths--index dir prefix
                            :require '(project romacs-agent-complete-paths))
             (lambda (done)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (when (eq cache romacs-agent-complete-paths--cache)
                     (setq romacs-agent-complete-paths--pending nil)
                     (condition-case failure
                         (let ((result (isolate-await done)))
                           (setq romacs-agent-complete-paths--scope (car result))
                           (setcdr (cdr cache) (cdr result)))
                       (error (message "Project paths: %s" (error-message-string failure))))
                     (romacs-agent-complete-refresh))))))
          (error (setq romacs-agent-complete-paths--pending nil)
                 (message "Project paths: %s" (error-message-string err)))))))
  (cddr romacs-agent-complete-paths--cache))

(defun romacs-agent-complete-paths--region ()
  "Return the active region's character range and buffer tick."
  (when (use-region-p)
    (list (region-beginning) (region-end) (buffer-modified-tick))))

(defun romacs-agent-complete-paths--reference (buffer suffix &optional region)
  "Return an action inserting a live BUFFER reference with SUFFIX or REGION."
  (let ((name (buffer-name buffer)))
    (lambda (_session beg end)
      (unless (and (buffer-live-p buffer) (equal name (buffer-name buffer)))
        (user-error "Buffer no longer available"))
      (when (and region (not (equal region (with-current-buffer buffer (romacs-agent-complete-paths--region)))))
        (user-error "Selected region changed"))
      (atomic-change-group
        (delete-region beg end)
        (goto-char beg)
        (insert (format "Romacs buffer %S" name)
                (if region (apply #'format " (characters %d to %d exclusive, tick %d)" region)
                  suffix))
        (when (eobp) (insert " "))))))

(defun romacs-agent-complete-paths--label (path)
  "Distinguish a file named PATH from the active region shortcut."
  (if (equal path "region") "./region" path))

(defun romacs-agent-complete-paths--buffers (dir suffix seen)
  "Build recent buffer rows relative to DIR with SUFFIX, recording SEEN paths."
  (let (region modified files others)
    (dolist (buffer (seq-take (buffer-list) 100))
      (unless (or (eq buffer (current-buffer)) (eq buffer (bound-and-true-p romacs-agent-composer--chat))
                  (string-match-p "\\` \\|[[:cntrl:]]" (buffer-name buffer)))
        (with-current-buffer buffer
          (let* ((file (buffer-file-name))
                 (path (cond ((null file) (romacs-agent-complete-paths--label (buffer-name)))
                             ((string-prefix-p dir file) (romacs-agent-complete-paths--label (substring file (length dir))))
                             (t file)))
                 (live (or (not file) (buffer-modified-p))))
            (when (and (not region) (string-empty-p suffix) (use-region-p))
              (setq region (list "@region" (concat "selection in " (buffer-name))
                                 (romacs-agent-complete-paths--reference
                                  buffer nil (romacs-agent-complete-paths--region)))))
            (unless (or (gethash path seen) (string-match-p "[[:cntrl:]]" path))
              (puthash path t seen)
              (let ((text (concat "@" path suffix)))
                (if live
                    (let ((row (list text (if file "modified buffer" "live buffer")
                                     (romacs-agent-complete-paths--reference buffer suffix))))
                      (if file (push row modified) (push row others)))
                  (push (list text "open file") files))))))))
    (nconc (and region (list region)) (nreverse modified) (nreverse files) (nreverse others))))

(defun romacs-agent-complete-paths--matches (query table)
  "Find literal or abbreviated QUERY matches in TABLE."
  (if (string-empty-p query) table
    (let ((completion-ignore-case t)
          (completion-regexp-list (list (regexp-quote query))))
      (or (all-completions "" table)
          (romacs-agent-complete-flex query table)))))

(defun romacs-agent-complete-paths--top (name files)
  "Keep the exact NAME even beyond the first 80 matching FILES."
  (let* ((query (if (equal name "./region") "region" name))
         (matches (romacs-agent-complete-paths--matches query files))
         (matches (if (string-suffix-p "/" query) (remove query matches) matches)))
    (seq-take (if (and (not (string-empty-p query)) (member query matches))
                  (cons query (remove query matches))
                matches)
              80)))

(defun romacs-agent-complete-paths (session query)
  "Complete @QUERY against live buffers and SESSION's working directory."
  (when-let* ((cwd (romacs-agent-cwd session))
              ((not (file-remote-p cwd))))
    (let* ((dir (file-name-as-directory (expand-file-name cwd)))
           (suffix (or (and (string-match ":[0-9]+\\(?:-[0-9]*\\)?\\'" query)
                            (match-string 0 query)) ""))
           (name (string-remove-suffix suffix query))
           (seen (make-hash-table :test #'equal))
           (buffers (romacs-agent-complete-paths--buffers dir suffix seen))
           (files (romacs-agent-complete-paths--files
                   dir (unless (file-name-absolute-p name) (file-name-directory name))))
           rows)
      (dolist (path (romacs-agent-complete-paths--top name files))
        (let ((directory (string-suffix-p "/" path))
              (file (romacs-agent-complete-paths--label path)))
          (unless (or (gethash file seen) (and directory (not (string-empty-p suffix))))
            (push (list (concat "@" file suffix) (if directory "directory" "file")) rows))))
      (or (append (mapcar (lambda (key) (assoc key buffers))
                          (romacs-agent-complete-paths--matches name (mapcar #'car buffers)))
                  (nreverse rows))
          (when romacs-agent-complete-paths--pending
            (list (list (concat "@" query) "Indexing files…" #'ignore)))))))

(provide 'romacs-agent-complete-paths)
;;; romacs-agent-complete-paths.el ends here
