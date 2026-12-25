;;; romacs-agent-complete-paths.el --- Draft references to files and buffers  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Keep file discovery off the input path.  Live buffers take precedence
;; over disk, and accepting a live reference leaves its target in the draft.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-core)
(require 'seq)
(require 'subr-x)

(declare-function romacs-agent-complete-flex "romacs-agent-complete-engine" (query table))
(declare-function project-current "project" (&optional maybe-prompt directory))
(declare-function project-files "project" (project &optional dirs))
(defvar project-files-relative-names)
(defvar isolate-boot)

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

(defun romacs-agent-complete-paths-start (dir prefix finish)
  "Index DIR for PREFIX and call FINISH with the result and any failure."
  (condition-case err
      (isolate-on-done
       (let ((isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot)))
         (isolate-spawn 'romacs-agent-complete-paths--index dir prefix
                        :require '(project romacs-agent-complete-paths)))
       (lambda (done)
         (condition-case failure
             (funcall finish (condition-case nil (isolate-await done) (quit nil)) nil)
           (error (funcall finish nil (error-message-string failure))))))
    (error (funcall finish nil (error-message-string err)))))

(defun romacs-agent-complete-paths--region ()
  "Return the active region's character range and buffer tick."
  (when (use-region-p)
    (list (region-beginning) (region-end) (buffer-modified-tick))))

(defun romacs-agent-complete-paths--reference (buffer suffix &optional region)
  "Return a resolver for a live BUFFER reference with SUFFIX or REGION."
  (let ((name (buffer-name buffer)))
    (lambda ()
      (unless (and (buffer-live-p buffer) (equal name (buffer-name buffer)))
        (user-error "Buffer no longer available"))
      (when (and region (not (equal region (with-current-buffer buffer (romacs-agent-complete-paths--region)))))
        (user-error "Selected region changed"))
      (concat (format "Romacs buffer %S" name)
              (if region (apply #'format " (characters %d to %d exclusive, tick %d)" region)
                suffix)))))

(defun romacs-agent-complete-paths--label (path)
  "Distinguish a file named PATH from the active region shortcut."
  (if (equal path "region") "./region" path))

(defun romacs-agent-complete-paths--buffers (dir suffix seen exclude)
  "Build recent buffer rows with SUFFIX, recording SEEN paths.
A file's is relative to DIR, or outside it from `~/'."
  (let (region modified files others)
    (dolist (buffer (seq-take (buffer-list) 100))
      (unless (or (memq buffer exclude)
                  (string-match-p "\\` \\|[[:cntrl:]]" (buffer-name buffer)))
        (with-current-buffer buffer
          (let* ((file (buffer-file-name))
                 (path (cond ((null file) (romacs-agent-complete-paths--label (buffer-name)))
                             ((string-prefix-p dir file) (romacs-agent-complete-paths--label (substring file (length dir))))
                             (t (abbreviate-file-name file))))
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

(defun romacs-agent-complete-paths--literal (query table)
  "The entries of TABLE that contain QUERY, in either case."
  (let ((completion-ignore-case t)
        (completion-regexp-list (list (regexp-quote query))))
    (all-completions "" table)))

(defun romacs-agent-complete-paths--matches (query table)
  "Find literal or abbreviated QUERY matches in TABLE."
  (if (string-empty-p query) table
    (or (romacs-agent-complete-paths--literal query table)
        (romacs-agent-complete-flex query table))))

(defvar romacs-agent-complete-paths--last nil
  "The last search of an index, (FILES QUERY LITERAL . MATCHES): its
matches, containing QUERY when LITERAL, else abbreviated by it.")

(defun romacs-agent-complete-paths--narrow (query files)
  "As `romacs-agent-complete-paths--matches' of QUERY in the index FILES.
What matches a longer query matched the one it goes on from: each key
reads the last one's matches, not the index."
  (if (string-empty-p query) files
    (pcase-let* ((`(,index ,before ,literal . ,matches) romacs-agent-complete-paths--last)
                 (on (and (eq index files) before (string-prefix-p before query)
                          ;; What it escaped is another query's.
                          (not (string-suffix-p "\\" before))))
                 (found (unless (and on (not literal))
                          (romacs-agent-complete-paths--literal query (if on matches files)))))
      (cdddr (setq romacs-agent-complete-paths--last
                   (cl-list* files query (and found t)
                             (or found (romacs-agent-complete-flex query (if (and on (not literal)) matches files)))))))))

(defun romacs-agent-complete-paths--top (name files)
  "Keep the exact NAME even beyond the first 80 matching FILES."
  (let* ((query (if (equal name "./region") "region" name))
         (matches (romacs-agent-complete-paths--narrow query files))
         (matches (if (string-suffix-p "/" query) (remove query matches) matches)))
    (seq-take (if (and (not (string-empty-p query)) (member query matches))
                  (cons query (remove query matches))
                matches)
              80)))

(defun romacs-agent-complete-paths (session query exclude files-for)
  "Complete @QUERY in SESSION using FILES-FOR, omitting buffers in EXCLUDE."
  (when-let* ((cwd (romacs-agent-cwd session))
              ((not (file-remote-p cwd))))
    (let* ((dir (file-name-as-directory (expand-file-name cwd)))
           (suffix (or (and (string-match ":[0-9]+\\(?:-[0-9]*\\)?\\'" query)
                            (match-string 0 query)) ""))
           (name (string-remove-suffix suffix query))
           (seen (make-hash-table :test #'equal))
           (buffers (romacs-agent-complete-paths--buffers dir suffix seen exclude))
           (files (funcall files-for dir (unless (file-name-absolute-p name) (file-name-directory name))))
           rows)
      (dolist (path (romacs-agent-complete-paths--top name files))
        (let ((directory (string-suffix-p "/" path))
              (file (romacs-agent-complete-paths--label path)))
          (unless (or (gethash file seen) (and directory (not (string-empty-p suffix))))
            (push (list (concat "@" file suffix) (if directory "directory" "file")) rows))))
      (append (mapcar (lambda (key) (assoc key buffers))
                      (romacs-agent-complete-paths--matches (abbreviate-file-name name) (mapcar #'car buffers)))
              (nreverse rows)))))

(provide 'romacs-agent-complete-paths)
;;; romacs-agent-complete-paths.el ends here
