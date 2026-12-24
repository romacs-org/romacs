;;; romacs-agent-edit.el --- File and buffer edits for agent tools -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
(require 'romacs-agent-calls)

(defun romacs-agent-tools--check-disk (buffer)
  "Refuse to replace BUFFER over a change on disk."
  (when (and (buffer-file-name buffer) (not (verify-visited-file-modtime buffer)))
    (user-error "%s changed on disk since the buffer was read. Read both versions and resolve or ask the user."
                (buffer-file-name buffer))))

(defun romacs-agent-tools--file-buffer (path)
  ;; Diagnose a conflict before find-file-noselect asks whether to revert.
  (when-let* ((buffer (get-file-buffer path))) (romacs-agent-tools--check-disk buffer))
  (find-file-noselect path))

(defun romacs-agent-tools--prepare-edit (buffer)
  "Back up BUFFER before its first edit and check for disk conflicts."
  (romacs-agent-tools--check-disk buffer)
  (when-let* ((session (romacs-agent-tools--caller))
              (dir (romacs-agent-tools--dir session))
              (name (or (buffer-file-name buffer) (buffer-name buffer)))
              (file (expand-file-name (concat (secure-hash 'sha1 name) ".pre") (expand-file-name "pre-images" dir))))
    (unless (file-exists-p file)
      (make-directory (file-name-directory file) t)
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region (point-min) (point-max) file nil 'silent))))
      (set-file-modes file #o600)
      (with-temp-file (concat file ".name") (insert name))))
  (romacs-agent-tools--check-disk buffer)
  (undo-boundary))

(defun romacs-agent-tools--no-prompts (handler)
  ;; All agents share a tool slot. A question here would stall every caller.
  (lambda (args)
    (let ((inhibit-interaction t))
      (condition-case nil (funcall handler args)
        (inhibited-interaction
         (user-error "Prompt blocked for %s. Compare disk and buffer, resolve changes or ask the user."
                     (or (gethash "path" args) (gethash "name" args))))))))

(defun romacs-agent-tools--live-buffer (name)
  (or (get-buffer name) (user-error "No buffer named %s" name)))

(defun romacs-agent-tools--buffer-edit (arguments)
  "Apply every edit, last first, as one undo group, or none."
  (romacs-mcp-check-instance arguments)
  (let* ((buffer (romacs-agent-tools--live-buffer (gethash "name" arguments)))
         (tick (gethash "expectedTick" arguments))
         (edits (append (gethash "edits" arguments) nil)))
    (with-current-buffer buffer
      (when (and (integerp tick) (/= tick (buffer-modified-tick)))
        (user-error "Buffer changed (tick %d, expected %d): read it again" (buffer-modified-tick) tick))
      (when buffer-read-only (user-error "Buffer %s is read-only" (buffer-name)))
      (let ((sorted (sort (mapcar (lambda (edit)
                                    (let ((start (gethash "start" edit)) (end (gethash "end" edit))
                                          (text (gethash "text" edit)))
                                      (unless (and (integerp start) (integerp end) (stringp text)
                                                   (<= (point-min) start end (point-max)))
                                        (user-error "Bad edit: start and end in %d..%d, and text" (point-min) (point-max)))
                                      (list start end text)))
                                  edits)
                          (lambda (a b) (> (car a) (car b))))))
        (cl-loop for (a b) on sorted while b
                 when (> (cadr b) (car a)) do (user-error "Edits overlap"))
        (romacs-agent-tools--prepare-edit buffer)
        ;; All or none: a failing edit (read-only text) undoes the others.
        (atomic-change-group
          (save-excursion
            (dolist (edit sorted)
              (goto-char (car edit))
              (delete-region (car edit) (cadr edit))
              (insert (nth 2 edit)))))
        (undo-boundary)
        (romacs-mcp--object "name" (buffer-name) "tick" (buffer-modified-tick) "size" (buffer-size))))))

(defun romacs-agent-tools--visit (arguments)
  (let* ((path (expand-file-name (gethash "path" arguments)))
         (buffer (romacs-agent-tools--file-buffer path))
         (line (gethash "line" arguments)))
    (with-current-buffer buffer
      (when (integerp line) (goto-char (point-min)) (forward-line (1- line)))
      (romacs-mcp--object "name" (buffer-name) "tick" (buffer-modified-tick) "modified" (if (buffer-modified-p) t :false)))))

(defun romacs-agent-tools--save-error ()
  "Save, returning any failure, including a question in a before-save hook."
  ;; basic-save-buffer demotes errors from before-save-hook and writes anyway.
  (let ((tag (make-symbol "prompt")) (previous signal-hook-function))
    (catch tag
      (let ((signal-hook-function
             (lambda (condition data)
               (when (eq condition 'inhibited-interaction) (throw tag (cons condition data)))
               (when previous (funcall previous condition data)))))
        (condition-case err (progn (save-buffer) nil)
          ((error quit) err))))))

(defun romacs-agent-tools--save-edit (path)
  "Signal before a write, return a warning if PATH may already have been written."
  (let ((before (file-attributes path)))
    (romacs-agent-tools--check-disk (current-buffer))
    (when-let* ((err (romacs-agent-tools--save-error)))
      ;; A writer or after-save hook can fail even after replacing the file.
      ;; Ignore access time, which a read alone may change.
      (if (and (buffer-modified-p)
               (ignore-errors (equal (nthcdr 5 before) (nthcdr 5 (file-attributes path)))))
          (signal (car err) (cdr err))
        (format "%s may already have been written. Check disk and buffer before retrying. %s"
                path (error-message-string err))))))

(defun romacs-agent-tools--replace (text save)
  "Replace the visited buffer with TEXT, keeping a refused SAVE reversible."
  (let* ((path buffer-file-name) (file (or buffer-file-truename path))
         (modified (buffer-modified-p)) (lock (file-locked-p file))
         accepted warning)
    (romacs-agent-tools--prepare-edit (current-buffer))
    (unwind-protect
        (progn
          (atomic-change-group
            (save-restriction
              (widen)
              (erase-buffer)
              (insert text))
            (when save (setq warning (romacs-agent-tools--save-edit path))))
          (setq accepted t))
      (unless accepted
        (restore-buffer-modified-p modified)
        (let ((now (file-locked-p file)))
          (cond ((and (not lock) (eq now t)) (unlock-file file))
                ((and (eq lock t) (not now)) (lock-file file))))))
    (undo-boundary)
    (when warning (user-error "%s" warning))))

(defun romacs-agent-tools--file-write (arguments)
  "Replace a file's buffer text; save only when asked."
  (romacs-mcp-check-instance arguments)
  (let* ((path (expand-file-name (gethash "path" arguments)))
         (buffer (romacs-agent-tools--file-buffer path)))
    (with-current-buffer buffer
      (when buffer-read-only (user-error "Buffer %s is read-only" (buffer-name)))
      (romacs-agent-tools--replace (gethash "text" arguments) (eq (gethash "save" arguments) t))
      (romacs-mcp--object "name" (buffer-name) "tick" (buffer-modified-tick)
                          "saved" (if (buffer-modified-p) :false t)))))

(provide 'romacs-agent-edit)
;;; romacs-agent-edit.el ends here
