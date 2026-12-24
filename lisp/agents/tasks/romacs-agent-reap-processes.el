;;; romacs-agent-reap-processes.el --- Detect shells owned by a supervisor -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; What still runs beside a session's supervisor: its unit's cgroup, or a
;; detached one's descendants.  A session with a shell running is at work,
;; so the reaper leaves it alone.  Nothing is stopped here.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-relay)

(defconst romacs-agent-tools--shells '("bash" "sh" "zsh" "dash" "fish" "ksh")
  "What a harness runs its commands in: one running means work goes on.")

(defun romacs-agent-tools--host-of (id host manifest)
  "(UNIT PID HARNESS) of the supervisor of session ID, as its HOST and
MANIFEST records (tables, or nil) say: UNIT nil when it runs detached,
HARNESS the harness's pid it records.  `dead' when its socket is gone or
PID is no longer that supervisor (`romacs-agent-tools--host-pid-p'), so
no other process is ever stopped; nil when its records name no pid."
  (let* ((socket (romacs-agent--host-socket id))
         (pid (and (hash-table-p host) (gethash "pid" host)))
         (unit (and (hash-table-p manifest) (romacs-agent--value (gethash "unit" manifest)))))
    (cond ((not (file-exists-p socket)) 'dead)
          ((not (integerp pid)) nil)
          ((not (romacs-agent-tools--host-pid-p pid host socket)) 'dead)
          (t (let ((harness (gethash "harness" host)))
               (list (and (stringp unit) unit) pid (and (integerp harness) harness)))))))

(defun romacs-agent-tools--processes (unit pid)
  "The pids a session's supervisor PID runs beside: its UNIT's cgroup when
it runs as that unit, else PID's descendants and the process group it
leads (`romacs-agent--term-detached'); detached, it shares its cgroup."
  (let* ((line (and unit (ignore-errors (with-temp-buffer (insert-file-contents (format "/proc/%d/cgroup" pid))
                                                          (buffer-string)))))
         (group (and line (string-match (format "^0::\\(.*/%s\\.service\\)$" (regexp-quote unit)) line)
                     (concat "/sys/fs/cgroup" (match-string 1 line)))))
    (if group
        (mapcan (lambda (procs) (mapcar #'string-to-number (split-string (with-temp-buffer (insert-file-contents procs)
                                                                                           (buffer-string)))))
                (directory-files-recursively group "\\`cgroup\\.procs\\'"))
      (romacs-agent-tools--detached-processes pid))))

(defconst romacs-agent-tools--ps-timeout 2)

(defun romacs-agent-tools--process-table ()
  "Fetch process relationships without per-pid attribute reads."
  (with-temp-buffer
    (let ((deadline (+ (float-time) romacs-agent-tools--ps-timeout))
          (ps (make-process :name "agent-ps" :command '("ps" "-A" "-o" "pid=,ppid=,pgid=")
                            :buffer (current-buffer) :connection-type 'pipe :noquery t :sentinel #'ignore)))
      (unwind-protect
          (while (and (process-live-p ps) (< (float-time) deadline))
            (accept-process-output ps 0.05 nil 1))
        (when (process-live-p ps) (delete-process ps)))
      (unless (and (eq (process-status ps) 'exit) (zerop (process-exit-status ps)) (> (buffer-size) 0))
        (error "Cannot check detached supervisor processes")))
    (goto-char (point-min))
    (let (rows)
      (while (not (eobp))
        (unless (looking-at (rx (* blank) (group (+ digit)) (+ blank) (group (+ digit))
                                (+ blank) (group (+ digit)) (* blank) line-end))
          (error "Cannot read process relationships"))
        (push (list (string-to-number (match-string 1)) (string-to-number (match-string 2))
                    (string-to-number (match-string 3))) rows)
        (forward-line 1))
      rows)))

(put 'romacs-agent-tools--process-table 'romacs-lint-cost '(wait . "waits for ps"))

(defun romacs-agent-tools--detached-processes (pid)
  "Return PID, its descendants and any members of a group it leads."
  (let ((children (make-hash-table)) (found (list pid)) (todo (list pid)) group leader)
    (pcase-dolist (`(,p ,parent ,pgid) (romacs-agent-tools--process-table))
      (push p (gethash parent children))
      (when (= pgid pid)
        (when (= pid p) (setq leader t))
        (push p group)))
    (while todo
      (dolist (child (gethash (pop todo) children)) (push child found) (push child todo)))
    (delete-dups (if leader (nconc group found) found))))

(defun romacs-agent-tools--working-p (session)
  "Whether SESSION's harness still works for something after its turn: a
shell it started runs among its processes."
  (when-let* ((pid (romacs-agent--host-pid session)))
    (condition-case err
        (cl-some (lambda (p) (member (alist-get 'comm (process-attributes p)) romacs-agent-tools--shells))
                 (romacs-agent-tools--processes (romacs-agent-unit session) pid))
      (error (message "Deferring sleep: %s" (error-message-string err)) t))))

(provide 'romacs-agent-reap-processes)
