;;; romacs-agent-complete-paths.el --- Draft references to files and buffers  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Keep file discovery off the input path.  Live buffers take precedence
;; over disk, and accepting a live reference leaves its target in the draft.

;;; Code:

(require 'romacs-agent-core)
(defvar romacs-agent-composer--chat)
(require 'seq)
(require 'subr-x)

(declare-function romacs-agent-complete-flex "romacs-agent-complete" (query table))
(declare-function romacs-agent-complete-refresh "romacs-agent-complete" ())
(declare-function project-current "project" (&optional maybe-prompt directory))
(declare-function project-files "project" (project &optional dirs))
(defvar project-files-relative-names)

(defun romacs-agent-complete-paths--index (dir)
  "Collect project paths relative to DIR in a worker."
  (let* ((default-directory dir)
         (project-files-relative-names t)
         (project (project-current nil dir))
         (files (if project (project-files project (list dir))
                  (directory-files dir nil directory-files-no-dot-files-regexp)))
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
    (nreverse paths)))

(defvar-local romacs-agent-complete-paths--cache nil
  "Current composer index as (DIRECTORY STARTED . PATHS).")

(defun romacs-agent-complete-paths--files (dir)
  "Request a fresh index for DIR when needed and return available paths."
  (unless (and (equal dir (car romacs-agent-complete-paths--cache))
               (< (- (float-time) (cadr romacs-agent-complete-paths--cache)) 60))
    (let* ((buffer (current-buffer))
           (prior (and (equal dir (car romacs-agent-complete-paths--cache))
                       (cddr romacs-agent-complete-paths--cache)))
           (cache (setq romacs-agent-complete-paths--cache (cons dir (cons (float-time) prior)))))
      (when (fboundp 'isolate-spawn)
        (condition-case err
            (isolate-on-done
             (isolate-spawn 'romacs-agent-complete-paths--index dir
                            :require '(project romacs-agent-complete-paths))
             (lambda (done)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (when (eq cache romacs-agent-complete-paths--cache)
                     (condition-case failure
                         (setcdr (cdr cache) (isolate-await done))
                       (error (message "Project paths: %s" (error-message-string failure))))
                     (romacs-agent-complete-refresh))))))
          (error (message "Project paths: %s" (error-message-string err)))))))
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

(defun romacs-agent-complete-paths--buffers (dir suffix seen)
  "Build recent buffer rows relative to DIR with SUFFIX, recording SEEN paths."
  (let (region modified files others)
    (dolist (buffer (seq-take (buffer-list) 100))
      (unless (or (eq buffer (current-buffer)) (eq buffer (bound-and-true-p romacs-agent-composer--chat))
                  (string-match-p "\\` \\|[[:cntrl:]]" (buffer-name buffer)))
        (with-current-buffer buffer
          (let* ((file (buffer-file-name))
                 (path (cond ((null file) (buffer-name))
                             ((string-prefix-p dir file) (substring file (length dir)))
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
    (when region (puthash "region" t seen))
    (nconc (and region (list region)) (nreverse modified) (nreverse files) (nreverse others))))

(defun romacs-agent-complete-paths--matches (query table)
  "Find literal or abbreviated QUERY matches in TABLE."
  (if (string-empty-p query) table
    (let ((completion-ignore-case t)
          (completion-regexp-list (list (regexp-quote query))))
      (or (all-completions "" table)
          (romacs-agent-complete-flex query table)))))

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
           (files (romacs-agent-complete-paths--files dir))
           rows)
      (dolist (file (seq-take (romacs-agent-complete-paths--matches name files) 80))
        (let ((directory (string-suffix-p "/" file)))
          (unless (or (gethash file seen) (and directory (not (string-empty-p suffix))))
            (push (list (concat "@" file suffix) (if directory "directory" "file")) rows))))
      (append (mapcar (lambda (key) (assoc key buffers))
                      (romacs-agent-complete-paths--matches name (mapcar #'car buffers)))
              (nreverse rows)))))

(provide 'romacs-agent-complete-paths)
;;; romacs-agent-complete-paths.el ends here
