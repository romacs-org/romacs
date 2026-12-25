;;; romacs-mcp-lint.el --- Deferred draft checks on pooled workers -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The main VM shares pending requests and serves frozen pages by cursor.
;; Workers read local sources, check calls and encode the resulting pages.

;;; Code:
(require 'cl-lib)
(require 'isolate)
(require 'romacs-call)

(declare-function romacs-lint-sources "romacs-lint-snippet" (sources &optional context observations))
(declare-function romacs-mcp-lint-pages "romacs-mcp-lint-pages" (report token wire-limit))
(declare-function romacs-mcp-defer "romacs-mcp-peer" (poll &optional deadline cleanup))
(declare-function romacs-mcp-deferred-retime "romacs-mcp-peer" (deadline))
(declare-function romacs-mcp-deferred-wake "romacs-mcp-peer" ())
(declare-function romacs-agent--uuid "romacs-agent-rpc" ())
(defvar romacs-mcp--output-limit)
(defvar romacs-mcp-full-access)

(defun romacs-mcp-lint--source (file)
  "Read local FILE as data in the worker, without visiting it."
  (let ((file-name-handler-alist nil)
        (coding-system-for-read 'utf-8))
    (unless (file-regular-p file) (user-error "Expected a regular file: %s" file))
    (with-temp-buffer
      (insert-file-contents file)
      (cons file (buffer-string)))))

(defun romacs-mcp-lint--style (sources)
  "Measure SOURCES with the runtime's checker, never the target tree's."
  (let ((batch (cl-loop for (path . text) in sources
                        when (and (string-search "\n" text)
                                  (not (string-match-p (format "[^%c-%c]" 0 #x10ffff) text)))
                        collect (vector (or path :null) text))))
    (when batch
      (condition-case nil
          (with-temp-buffer
            (insert (decode-coding-string (json-serialize (vconcat batch)) 'utf-8))
            (let ((coding-system-for-write 'utf-8)
                  (coding-system-for-read 'utf-8)
                  (tool (expand-file-name "romacs_lisp_style.py" data-directory)))
              (unless (zerop (call-process-region (point-min) (point-max)
                                                  "python3" t t nil "-I" "-S" tool))
                (error "Style checker failed"))
              (goto-char (point-min))
              (json-parse-buffer :object-type 'plist)))
        (error
         [(:rule "style-incomplete" :level "hint" :line 1 :symbol "style"
           :message "Size checks unavailable. Check Python 3 and the Romacs runtime.")])))))

(defun romacs-mcp-lint--signature (name)
  "Observe NAME without interning it, invoking it or following autoloads."
  (romacs-call-signature (intern-soft name)))

(defun romacs-mcp-lint--snapshot (names)
  "Capture only requested function signatures for NAMES at admission."
  (romacs-mcp-lint--check-access t)
  (unless (and (vectorp names) (> (length names) 0))
    (user-error "Expected a nonempty image array"))
  (let ((seen (make-hash-table :test #'equal)) rows)
    (mapc (lambda (name)
            (unless (and (stringp name) (> (length name) 0))
              (user-error "Expected a function name in image"))
            (unless (gethash name seen)
              (puthash name t seen)
              (push (list name (romacs-mcp-lint--signature name)) rows)))
          names)
    (nreverse rows)))

(defun romacs-mcp-lint--recheck (snapshot)
  "Reject the first signature that changed since admission in SNAPSHOT."
  (cl-loop for (name old) in snapshot
           for new = (romacs-mcp-lint--signature name)
           unless (equal old new)
           do (user-error "Image signature for %s changed from %s to %s. Please retry romacs_lint"
                          name (if (consp old) (romacs-call-range old) old)
                          (if (consp new) (romacs-call-range new) new))))

(defun romacs-mcp-lint--run (input token wire-limit)
  "Analyze INPUT and encode pages for TOKEN within WIRE-LIMIT."
  (let* ((code (if (stringp input) input (nth 3 input)))
         (sources (if code (list (cons nil code))
                    (mapcar #'romacs-mcp-lint--source (car input))))
         (context (and (listp input) (mapcar #'romacs-mcp-lint--source (cadr input))))
         (observations (and (listp input)
                            (cl-loop for (name live) in (nth 2 input)
                                     collect (list name live (romacs-mcp-lint--signature name)))))
         (report (romacs-lint-sources sources context observations)))
    (setf (plist-get report :findings)
          (vconcat (plist-get report :findings) (romacs-mcp-lint--style sources)))
    (romacs-mcp-lint-pages report token wire-limit)))

(cl-defstruct romacs-mcp-lint--job
  (token (secure-hash 'sha256 (romacs-agent--uuid))) (users 0) future pages)
(defvar romacs-mcp-lint--jobs (make-hash-table :test #'equal))
(defvar romacs-mcp-lint--reports (make-hash-table :test #'equal))

(defun romacs-mcp-lint--check-access (files)
  "Check current access before reading or disclosing FILES."
  (when (and files (not romacs-mcp-full-access))
    (user-error "File and image lint require full access")))

(defun romacs-mcp-lint--page (token index)
  "Return page INDEX, renewing TOKEN while its report is in use."
  (let ((report (gethash token romacs-mcp-lint--reports)))
    (unless (and report (< index (length (car report))))
      (user-error "Invalid or expired lint cursor"))
    (romacs-mcp-lint--check-access (nth 1 report))
    (when (nth 2 report) (cancel-timer (nth 2 report)))
    (setf (nth 2 report)
          (run-at-time 600 nil #'remhash token romacs-mcp-lint--reports))
    (aref (car report) index)))

(defun romacs-mcp-lint--start (job input)
  "Start JOB once for all requests admitted before INPUT is read."
  ;; A new file request after dispatch must observe intervening edits.
  (when (listp input) (remhash input romacs-mcp-lint--jobs))
  (let ((isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot)))
    (isolate-on-done
     (setf (romacs-mcp-lint--job-future job)
           (isolate-spawn 'romacs-mcp-lint--run input
                          (romacs-mcp-lint--job-token job) romacs-mcp--output-limit
                          :require '(romacs-mcp-lint romacs-mcp-lint-pages romacs-lint-snippet
                                     romacs-agent-api romacs-agent-budget
                                     romacs-agent-service-history romacs-syntax)))
     (lambda (_) (romacs-mcp-deferred-wake)))))

(defconst romacs-mcp-lint--look-again 2
  "Seconds until a request looks at its check again unless woken: a wake
that went amiss costs that much, never the answer.")

(defun romacs-mcp-lint--poll (job input)
  "Share JOB's encoded result, rechecking INPUT for each subscriber."
  (romacs-mcp-lint--check-access (listp input))
  ;; Off the clock before it looks, so an end after the look wakes it.  A
  ;; batch server stays on the clock: its polls are what pump the worker.
  (unless noninteractive
    (romacs-mcp-deferred-retime (+ (float-time) romacs-mcp-lint--look-again)))
  (let ((future (or (romacs-mcp-lint--job-future job)
                    (romacs-mcp-lint--start job input))))
    ;; Standalone batch servers may have no command loop pumping workers.
    (when (and noninteractive (not (isolate-future-done-p future)))
      (let ((isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot)))
        (isolate-poll)))
    (when (isolate-future-done-p future)
      (romacs-mcp-lint--check-access (listp input))
      (let* ((cached (romacs-mcp-lint--job-pages job))
             (pages (or cached (isolate-await future))))
        (when-let* ((snapshot (and (listp input) (nth 2 input))))
          (romacs-mcp-lint--recheck snapshot))
        (unless cached
          (when (> (length pages) 1)
            (let ((token (romacs-mcp-lint--job-token job)))
              (puthash token (list pages (listp input) nil) romacs-mcp-lint--reports)
              (romacs-mcp-lint--page token 0)))
          (setf (romacs-mcp-lint--job-pages job) pages))
        (list (aref pages 0))))))

(defun romacs-mcp-lint--subscribe (input)
  "Share an outstanding check of INPUT until its last subscriber retires."
  (let ((job (or (gethash input romacs-mcp-lint--jobs)
                 (puthash input (make-romacs-mcp-lint--job) romacs-mcp-lint--jobs))))
    (cl-incf (romacs-mcp-lint--job-users job))
    (romacs-mcp-defer
     (lambda () (romacs-mcp-lint--poll job input)) nil
     (lambda ()
       (when (zerop (cl-decf (romacs-mcp-lint--job-users job)))
         (when (eq job (gethash input romacs-mcp-lint--jobs))
           (remhash input romacs-mcp-lint--jobs))
         (when-let* ((future (romacs-mcp-lint--job-future job))
                     ((not (isolate-future-done-p future))))
           (isolate-future-cancel future)))))))

(defun romacs-mcp-lint--paths (paths root &optional field)
  "Resolve PATHS against ROOT before dispatch."
  (romacs-mcp-lint--check-access t)
  (unless (and (vectorp paths) (> (length paths) 0))
    (user-error "Expected nonempty %s array" (or field "files")))
  (let ((file-name-handler-alist nil))
    (mapcar (lambda (path)
              (unless (and (stringp path) (> (length path) 0))
                (user-error "Expected a file name"))
              (expand-file-name path (expand-file-name (or root default-directory))))
            paths)))

(defun romacs-mcp-lint (arguments)
  "Dispatch one check or retrieve a completed page from ARGUMENTS."
  (let ((code (gethash "code" arguments))
        (file (gethash "file" arguments))
        (files (gethash "files" arguments))
        (context (gethash "context" arguments))
        (image (gethash "image" arguments))
        (root (gethash "worktree" arguments))
        (cursor (gethash "cursor" arguments)))
    (when (and image (not (or code file files cursor))) (setq code ""))
    (unless (and (not (and cursor image)) (= 1 (length (delq nil (list code file files cursor))))
                 (or file files (not (or root context))))
      (user-error "Supply exactly one of code, file, files or cursor; worktree and context are for files"))
    (cond
     (cursor
      (unless (string-match "\\`\\([0-9a-f]\\{64\\}\\):\\([1-9][0-9]*\\)\\'" cursor)
        (user-error "Invalid lint cursor"))
      (romacs-mcp-lint--page (match-string 1 cursor)
                             (string-to-number (match-string 2 cursor))))
     ((and code (not image)) (romacs-mcp-lint--subscribe code))
     (t (romacs-mcp-lint--subscribe
         (list (unless code (romacs-mcp-lint--paths (if file (vector file) files) root))
               (and context (romacs-mcp-lint--paths context root "context"))
               (and image (romacs-mcp-lint--snapshot image)) code))))))

(provide 'romacs-mcp-lint)
;;; romacs-mcp-lint.el ends here
