;;; romacs-agent-places.el --- Where sessions work  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session works where its commands and edits go, not in its recorded
;; directory, which often stays at the main checkout.  Each tool call is
;; counted for the Git worktree it runs in: a command by the directory it
;; changes to, an edit by its file, one that names neither by the
;; session's directory.  The counts are kept in the session's own
;; directory, so a restart does not forget them.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-core)

(cl-defstruct (romacs-agent-places (:constructor romacs-agent-places--make) (:copier nil))
  "Where a session works and what it was told.
USED is ((ROOT CALLS . TIME)...), how many tool calls went to a worktree
and when the last did, latest first.  TOLD is ((LEAD . MEETINGS)...),
what it was told it shares with a colleague, each meeting as
`romacs-agent-colleagues--strong' has it.  UNSAVED when its file does not
say so yet."
  used told unsaved)

(defvar romacs-agent-places--known (make-hash-table :test #'equal)
  "Session ids to their `romacs-agent-places'.")

(defvar romacs-agent-places--calls nil
  "Tool calls not placed yet, as (ID . DIRECTORIES), newest first.
DIRECTORIES is nil when the call named none.")

(defvar romacs-agent-places-marked nil "Worktree roots to scan next.")

(defvar romacs-agent-places--roots (make-hash-table :test #'equal)
  "Directories to the worktree root holding them, or `none'.")

(defconst romacs-agent-places--editors '("Edit" "Write" "MultiEdit" "NotebookEdit")
  "The tools that change a file they name.")

(defun romacs-agent-places--file (id)
  "The file keeping session ID's place across restarts."
  (expand-file-name "places" (expand-file-name id (romacs-agent--state-root))))

(defun romacs-agent-places-of (id)
  "Session ID's place, read from its file when first asked for."
  (with-memoization (gethash id romacs-agent-places--known)
    (let ((kept (ignore-errors
                  (with-temp-buffer
                    (insert-file-contents (romacs-agent-places--file id))
                    (read (current-buffer))))))
      (romacs-agent-places--make :used (plist-get kept :used) :told (plist-get kept :told)))))

(defun romacs-agent-places--write (id place)
  "Write session ID's PLACE when its file is behind."
  (when (and (romacs-agent-places-unsaved place)
             (file-directory-p (file-name-directory (romacs-agent-places--file id))))
    (setf (romacs-agent-places-unsaved place) nil)
    (with-demoted-errors "romacs-agent-places: %S"
      (let ((print-length nil) (print-level nil))
        (write-region (prin1-to-string (list :used (romacs-agent-places-used place)
                                             :told (romacs-agent-places-told place)))
                      nil (romacs-agent-places--file id) nil 'silent)))))

(defconst romacs-agent-places--recent 86400
  "How many seconds after its last tool call there a session has left a worktree.")

(defun romacs-agent-places-recent (id)
  "Where session ID works, as ((ROOT . CALLS)...), what it left forgotten."
  (let ((place (romacs-agent-places-of id)) (since (- (float-time) romacs-agent-places--recent)))
    (cl-loop for (root calls . time) in (setf (romacs-agent-places-used place)
                                              (cl-remove-if (lambda (use) (< (cddr use) since))
                                                            (romacs-agent-places-used place)))
             collect (cons root calls))))

(defun romacs-agent-places-save ()
  "Write the places that changed, and forget those of sessions let go."
  (dolist (id (hash-table-keys romacs-agent-places--known))
    (romacs-agent-places--write id (gethash id romacs-agent-places--known))
    (unless (romacs-agent-loaded id) (remhash id romacs-agent-places--known))))

(defun romacs-agent-places-pending-p ()
  "Whether tool calls or worktrees noted since still wait."
  (or romacs-agent-places--calls romacs-agent-places-marked))

(defconst romacs-agent-places--directory-regexp
  "\\(?:\\`\\|[ \t\n;&|('\"]\\)\\(?:cd\\|pushd\\|-C\\)[ \t]+\\\\?[\"']?\\([~/][^] \t\n\"';&|()\\]*\\)"
  "A command's change to an absolute directory.")

(defun romacs-agent-places--directories (name input)
  "The directories tool NAME called with INPUT works in, as far as it says.
A file it only reads is none."
  (when (hash-table-p input)
    (let ((command (gethash "command" input)) (changes (gethash "changes" input))
          (path (gethash "file_path" input)) (from 0) (found nil))
      (cond ((equal name "Bash")
             (when (stringp command)
               (let ((command (substring command 0 (min 4000 (length command)))))
                 (while (string-match romacs-agent-places--directory-regexp command from)
                   (setq from (match-end 0))
                   (push (match-string 1 command) found))))
             (or found (let ((cwd (gethash "cwd" input))) (and (stringp cwd) (list cwd)))))
            ((not (member name romacs-agent-places--editors)) nil)
            ((vectorp changes)
             (cl-loop for change across changes
                      for path = (and (hash-table-p change) (gethash "path" change))
                      when (stringp path) collect path))
            ((stringp path) (list path))))))

(defun romacs-agent-places--root (directory)
  "The root of the Git worktree holding DIRECTORY, or nil."
  (when (> (hash-table-count romacs-agent-places--roots) 4000)
    (clrhash romacs-agent-places--roots))
  (let ((root (gethash directory romacs-agent-places--roots)))
    (unless root
      (setq root (if-let* (((not (file-remote-p directory)))
                           (found (locate-dominating-file directory ".git")))
                     (directory-file-name (file-truename found))
                   'none))
      ;; One yet to be made may turn out to be a worktree of its own.
      (when (or (file-remote-p directory) (file-exists-p directory))
        (puthash directory root romacs-agent-places--roots)))
    (unless (eq root 'none) root)))

(defun romacs-agent-places--use (id directories)
  "Count a tool call of session ID in the worktrees of DIRECTORIES."
  (let ((place (romacs-agent-places-of id)))
    (dolist (root (delete-dups (delq nil (mapcar #'romacs-agent-places--root directories))))
      (let ((calls (1+ (or (cadr (assoc root (romacs-agent-places-used place))) 0))))
        (setf (romacs-agent-places-used place)
              (cons (cl-list* root calls (float-time))
                    (cl-remove root (romacs-agent-places-used place) :key #'car :test #'equal))
              (romacs-agent-places-unsaved place) t)
        (cl-pushnew root romacs-agent-places-marked :test #'equal)))))

(defun romacs-agent-places-count ()
  "Place the tool calls noted since the last round."
  (let ((calls (nreverse romacs-agent-places--calls)))
    (setq romacs-agent-places--calls nil)
    (pcase-dolist (`(,id . ,directories) calls)
      (when-let* ((session (romacs-agent-loaded id)))
        (romacs-agent-places--use
         id (or directories (and (romacs-agent-cwd session) (list (romacs-agent-cwd session)))))))))

(defun romacs-agent-places-note (id event)
  "Note where session ID's tool call EVENT works, to be placed later.
Its end marks where the session last worked, which it may have changed."
  (let ((name (plist-get event :name)))
    (if (eq (plist-get event :state) 'started)
        (when (member name (cons "Bash" romacs-agent-places--editors))
          (push (cons id (romacs-agent-places--directories name (plist-get event :input))) romacs-agent-places--calls))
      (when-let* ((place (gethash id romacs-agent-places--known)) (last (caar (romacs-agent-places-used place))))
        (cl-pushnew last romacs-agent-places-marked :test #'equal)))))

(provide 'romacs-agent-places)
;;; romacs-agent-places.el ends here
