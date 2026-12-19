;;; romacs-agent-complete-discovery.el --- Per-client draft discovery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep asynchronous path, skill and issue discovery local to each client.
;; Cancel obsolete work when the client changes scope or disconnects.

;;; Code:

(require 'romacs-agent-core)

(autoload 'romacs-agent-complete-paths "romacs-agent-complete-paths")
(autoload 'romacs-agent-complete-paths-start "romacs-agent-complete-paths")
(autoload 'romacs-agent-complete-skills-start "romacs-agent-complete-skills")
(autoload 'romacs-agent-complete-issues-start "romacs-agent-complete-issues")

(cl-defstruct (romacs-agent-complete-state
               (:constructor romacs-agent-complete-state-create (&optional refresh exclude)))
  "Client discovery caches with a zero-argument REFRESH and buffers to EXCLUDE."
  refresh exclude paths skills issues)

(cl-defstruct (romacs-agent-complete--cache (:conc-name romacs-agent-complete--))
  key rows loaded expiry pending error process future timer)

(defun romacs-agent-complete--source (state trigger)
  (pcase trigger
    (?@ (romacs-agent-complete-state-paths state))
    (?$ (romacs-agent-complete-state-skills state))
    (?# (romacs-agent-complete-state-issues state))))

(defun romacs-agent-complete-pending-p (state trigger)
  "Whether STATE has an outstanding request for TRIGGER."
  (when-let* ((cache (romacs-agent-complete--source state trigger)))
    (romacs-agent-complete--pending cache)))

(defun romacs-agent-complete-error (state trigger)
  "Return the latest failure string for TRIGGER in STATE, or nil."
  (when-let* ((cache (romacs-agent-complete--source state trigger)))
    (romacs-agent-complete--error cache)))

(defun romacs-agent-complete--cancel (cache)
  (when cache
    (setf (romacs-agent-complete--pending cache) nil)
    (when-let* ((timer (romacs-agent-complete--timer cache)))
      (cancel-timer timer))
    (when-let* ((future (romacs-agent-complete--future cache)))
      (isolate-future-cancel future))
    (when-let* ((process (romacs-agent-complete--process cache))
                ((processp process))
                ((process-live-p process)))
      (delete-process process))))

(defun romacs-agent-complete-dispose (state)
  "Invalidate callbacks and release discoveries held by STATE."
  (let ((caches (mapcar (lambda (trigger) (romacs-agent-complete--source state trigger))
                        '(?@ ?$ ?#))))
    (setf (romacs-agent-complete-state-refresh state) nil
          (romacs-agent-complete-state-exclude state) nil
          (romacs-agent-complete-state-paths state) nil
          (romacs-agent-complete-state-skills state) nil
          (romacs-agent-complete-state-issues state) nil)
    (mapc #'romacs-agent-complete--cancel caches)))

(defun romacs-agent-complete--finish (state cache rows &optional failure ttl)
  (when (romacs-agent-complete--pending cache)
    (when-let* ((timer (romacs-agent-complete--timer cache)))
      (cancel-timer timer))
    (setf (romacs-agent-complete--timer cache) nil
          (romacs-agent-complete--future cache) nil
          (romacs-agent-complete--process cache) nil
          (romacs-agent-complete--pending cache) nil
          (romacs-agent-complete--error cache) failure
          (romacs-agent-complete--expiry cache) (and ttl (+ (float-time) ttl)))
    (unless failure
      (setf (romacs-agent-complete--loaded cache) t
            (romacs-agent-complete--rows cache) rows))
    (when-let* ((refresh (romacs-agent-complete-state-refresh state)))
      (funcall refresh))))

(defun romacs-agent-complete--files (state dir prefix)
  (let* ((cache (romacs-agent-complete-state-paths state))
         (key (and cache (romacs-agent-complete--key cache)))
         (same (and (equal dir (car key))
                    (or (eq (cdr key) 'project) (equal prefix (cdr key))))))
    (unless (and same (< (float-time) (romacs-agent-complete--expiry cache)))
      (romacs-agent-complete--cancel cache)
      (setq cache (make-romacs-agent-complete--cache
                   :key (cons dir prefix) :expiry (+ (float-time) 60) :pending t
                   :rows (and same (romacs-agent-complete--rows cache))))
      (setf (romacs-agent-complete-state-paths state) cache)
      (let* ((finish (lambda (result failure)
                       (when (and result (romacs-agent-complete--pending cache))
                         (setf (romacs-agent-complete--key cache) (cons dir (car result))))
                       (romacs-agent-complete--finish state cache (cdr result) failure 60)))
             (future (romacs-agent-complete-paths-start dir prefix finish)))
        (when (romacs-agent-complete--pending cache)
          (setf (romacs-agent-complete--future cache) future))))
    (romacs-agent-complete--rows cache)))

(defun romacs-agent-complete--skills (session state)
  (let* ((cwd (romacs-agent-cwd session))
         (key (list (romacs-agent-harness session) (romacs-agent-provider session)
                    (romacs-agent-config-dir session) cwd))
         (cache (romacs-agent-complete-state-skills state))
         (same (and cache (equal key (romacs-agent-complete--key cache)))))
    (unless (and same (or (romacs-agent-complete--pending cache)
                          (< (float-time) (romacs-agent-complete--expiry cache))))
      (romacs-agent-complete--cancel cache)
      (setq cache (make-romacs-agent-complete--cache
                   :key key :pending t :rows (and same (romacs-agent-complete--rows cache))))
      (setf (romacs-agent-complete-state-skills state) cache)
      (let ((process (romacs-agent-complete-skills-start
                      session (lambda (rows failure)
                                (romacs-agent-complete--finish state cache rows failure (if failure 30 300))))))
        (when (romacs-agent-complete--pending cache)
          (setf (romacs-agent-complete--process cache) process))))
    (romacs-agent-complete--rows cache)))

(defun romacs-agent-complete--github (session state)
  (let* ((dir (romacs-agent-cwd session))
         (cache (romacs-agent-complete-state-issues state)))
    (unless (and cache (equal dir (romacs-agent-complete--key cache)))
      (romacs-agent-complete--cancel cache)
      (setf (romacs-agent-complete-state-issues state)
            (and dir (not (file-remote-p dir)) (make-romacs-agent-complete--cache :key dir))))
    (romacs-agent-complete-state-issues state)))

(defun romacs-agent-complete-fetch (session state)
  "Request up to 100 open GitHub issues and pull requests for SESSION in STATE."
  (when-let* ((cache (romacs-agent-complete--github session state))
              ((not (romacs-agent-complete--pending cache))))
    (setf (romacs-agent-complete--pending cache) t
          (romacs-agent-complete--error cache) nil)
    (let ((process (romacs-agent-complete-issues-start
                    (romacs-agent-cwd session)
                    (lambda (rows failure)
                      (romacs-agent-complete--finish state cache rows failure)))))
      (when (romacs-agent-complete--pending cache)
        (setf (romacs-agent-complete--process cache) process
              (romacs-agent-complete--timer cache)
              (run-at-time 30 nil (lambda ()
                                    (when (process-live-p process) (delete-process process)))))))))

(defun romacs-agent-complete-discover (session trigger query state)
  "Return source rows for SESSION's TRIGGER and QUERY using client STATE.
Each row holds text, description and optionally the symbol fetch or a
zero-argument function returning validated live reference text."
  (pcase trigger
    (?@ (romacs-agent-complete-paths
         session query (romacs-agent-complete-state-exclude state)
         (lambda (dir prefix) (romacs-agent-complete--files state dir prefix))))
    (?$ (romacs-agent-complete--skills session state))
    (?# (when-let* ((cache (romacs-agent-complete--github session state)))
          (append (romacs-agent-complete--rows cache)
                  (unless (romacs-agent-complete--pending cache)
                    (list (list (if (romacs-agent-complete--loaded cache) "#refresh" "#fetch")
                                "Load open GitHub issues and PRs with gh" 'fetch))))))))

(provide 'romacs-agent-complete-discovery)
;;; romacs-agent-complete-discovery.el ends here
