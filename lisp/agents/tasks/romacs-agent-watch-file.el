;;; romacs-agent-watch-file.el --- File snapshots and notices -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Reads a watched file: its version, the entries under a section, and which
;; of them are new.  The watch itself, its state and its messages are in
;; romacs-agent-watch.el and romacs-agent-watch-state.el.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-mcp)

;;; Watching a file

(defun romacs-agent-watch--file-lines (file)
  "Read FILE's lines as UTF-8, replacing raw bytes, signaling a read failure."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8)) (insert-file-contents file))
    (split-string (romacs-mcp--unicode (buffer-string)) "\n")))

(defun romacs-agent-watch--section-entries (lines section)
  "The entries in LINES under SECTION, or anywhere if SECTION is nil.
Each is (KEY . LINE), with KEY the first word after a list marker."
  (let ((in (null section)) (entries nil))
    (dolist (line lines (nreverse entries))
      (cond ((string-match "\\`#+[ \t]+\\(.*\\)" line)
             (setq in (or (null section) (equal (string-trim (match-string 1 line)) section))))
            ((and in (string-match "\\`[ \t]*\\(?:[-*+][ \t]+\\)?\\([^ \t]+\\)" line))
             (push (cons (match-string 1 line) (string-trim line)) entries))))))

(defun romacs-agent-watch--entries (file section)
  "Read FILE's entries under SECTION, or all sections if SECTION is nil."
  (romacs-agent-watch--section-entries (romacs-agent-watch--file-lines file) section))

(defun romacs-agent-watch--file-version (file)
  "Return FILE's version, following a symlink to its target."
  (let ((attributes (file-attributes file)))
    (when (stringp (file-attribute-type attributes))
      (setq attributes (file-attributes (file-chase-links file))))
    (if attributes
        (list (file-attribute-file-identifier attributes)
              (file-attribute-size attributes)
              (file-attribute-modification-time attributes)
              (file-attribute-status-change-time attributes))
      :missing)))

(defun romacs-agent-watch--file-view (file)
  "Get FILE's (VERSION . ENTRIES-FUNCTION) for one poll.
The function reads the file once, on demand, and caches each section's entries."
  (let ((content nil) (sections nil))
    (cons (romacs-agent-watch--file-version file)
          (lambda (section)
            (let ((result (with-memoization content
                            (condition-case err (cons :ok (romacs-agent-watch--file-lines file))
                              (error err))))
                  (cache (with-memoization sections (make-hash-table :test #'equal))))
              (unless (eq (car result) :ok) (signal (car result) (cdr result)))
              (cdr (with-memoization (gethash section cache)
                     (cons :ok (romacs-agent-watch--section-entries (cdr result) section)))))))))

(defun romacs-agent-watch--new-entries (entries seen)
  "Return the ENTRIES with keys absent from SEEN, in file order."
  (let ((keys (make-hash-table :test #'equal)))
    (dolist (key seen) (puthash key t keys))
    (cl-remove-if (lambda (entry) (gethash (car entry) keys)) entries)))

(defun romacs-agent-watch--notice (entries)
  "Return the newest complete ENTRIES fitting 20 lines and 16 KB."
  (let ((remaining 16000) (omitted (length entries)) lines)
    (catch 'full
      (dolist (entry (reverse (last entries 20)))
        (cl-decf remaining (1+ (string-bytes (cdr entry))))
        (when (< remaining 0) (throw 'full nil))
        (push (cdr entry) lines)
        (cl-decf omitted)))
    (when (> omitted 0) (push (format "[%d omitted. Read the file for all entries.]" omitted) lines))
    (string-join lines "\n")))

(provide 'romacs-agent-watch-file)
