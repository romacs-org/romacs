;;; romacs-agent-claude-history.el --- Read Claude Code transcripts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Discover Claude Code transcripts and decode their recorded conversations.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-transcript)
(require 'romacs-agent-record)
(require 'romacs-agent-claude-messages)

(defun romacs-agent-claude-history--keep (object)
  "Whether Claude Code's transcript line OBJECT is a message's."
  (member (gethash "type" object) '("user" "message" "assistant")))

(defconst romacs-agent--claude-project-max 200
  "The longest project name Claude Code files under projects/ as it is:
a longer one is cut there and given a hash this cannot make.")

(defun romacs-agent--claude-project (directory)
  "The directory under projects/ where Claude Code files the
conversations run in DIRECTORY: its path, each character but an ASCII
letter or digit a hyphen."
  (replace-regexp-in-string "[^A-Za-z0-9]" "-" (directory-file-name (expand-file-name directory))))

(defun romacs-agent-claude-history--file (dir id cwd)
  "Where Claude Code run in CWD keeps session ID's transcript under DIR,
or nil when that cannot be told: for no CWD, a remote one, or one whose
project's name is longer than Claude Code keeps."
  (when (and cwd (not (file-remote-p cwd)))
    ;; Claude Code sees CWD with its links resolved.
    (let ((project (romacs-agent--claude-project (file-truename cwd))))
      (when (<= (length project) romacs-agent--claude-project-max)
        (expand-file-name (format "projects/%s/%s.jsonl" project id) dir)))))

(defun romacs-agent-claude-history--find (dir id &optional cwd)
  "Claude Code's transcript of session ID under DIR, in whichever
project it was run, or nil.  Of several, the one in CWD's project: run
there, Claude Code resumes from that one and writes to it."
  (let ((own (romacs-agent-claude-history--file dir id cwd)))
    (if (and own (file-exists-p own)) own
      ;; Its name is known: a wildcard would list every project's files.
      (let ((projects (expand-file-name "projects" dir)) (name (concat id ".jsonl")))
        (when (file-accessible-directory-p projects)
          (cl-loop for project in (directory-files projects t directory-files-no-dot-files-regexp)
                   for file = (expand-file-name name project)
                   when (file-exists-p file) return file))))))

(defun romacs-agent-claude-history--turn-start (content mode &optional uuid stamp)
  "Events beginning a turn from CONTENT in MODE at STAMP, tagged with UUID,
or nil."
  (unless (and (vectorp content) (romacs-agent--claude-tool-result-p content))
    (let ((text (romacs-agent--text-of content))
          (extra (and (stringp uuid) (list :uuid uuid))))
      (if-let* ((incoming (romacs-agent--claude-incoming text)))
          (mapcar (lambda (note) (append (list :type 'arrival :time (romacs-agent-transcript-time stamp)) note extra)) incoming)
        (when (and (or (stringp content) (vectorp content)) (romacs-agent-transcript-title text))
          (list (list :type 'meta :permission-mode mode)
                (append (list :type 'input :text text :time (romacs-agent-transcript-time stamp)) extra)))))))

(defun romacs-agent-claude-history--user (line turn)
  "Events of a user LINE in TURN, including standalone Claude cancellation records."
  (let* ((content (gethash "content" (gethash "message" line)))
         (text (cond ((stringp content) content)
                     ((and (vectorp content) (= (length content) 1) (hash-table-p (aref content 0))
                           (equal (gethash "type" (aref content 0)) "text"))
                      (gethash "text" (aref content 0))))))
    (cond
     ((and (not (stringp (gethash "promptId" line)))
           (member text '("[Request interrupted by user]" "[Request interrupted by user for tool use]")))
      (list (list :type 'done :error t :interrupted t :reason text
                  :duration (romacs-agent-transcript-duration turn (gethash "timestamp" line)))))
     ((romacs-agent-claude-history--turn-start content (gethash "permissionMode" line)
                                              (romacs-agent--value (gethash "uuid" line)) (gethash "timestamp" line)))
     ((vectorp content)
      (cl-remove-if-not (lambda (ev) (eq (plist-get ev :type) 'tool))
                        (romacs-agent--claude-user-events line (romacs-agent--value (gethash "parent_tool_use_id" line)) nil))))))

(defun romacs-agent-claude-history--events (objects &optional above below)
  "Read transcript OBJECTS, optionally tagged by coordinate, as events.
ABOVE and BELOW indicate earlier and later pages.  A turn still open
at the end of the last page closes provisionally."
  (let ((events nil) (turn (and above 'above)) (last nil) (model nil))
    (cl-flet ((close (&optional provisional)
                ;; A turn begun above ends here when it showed anything.
                (when (if (eq turn 'above) events turn)
                  (push (append (list :type 'done :duration (and (stringp turn) (romacs-agent-transcript-duration turn last)))
                                (and provisional (list :provisional t)))
                        events))
                (setq turn nil))
              (emit (event at) (push (if at (append event (list :at at)) event) events)))
      (dolist (entry objects)
        (let* ((tagged (and (consp entry) (hash-table-p (cdr entry))))
               (at (and tagged (car entry)))
               (line (if tagged (cdr entry) entry)))
          (cond
           ((not (hash-table-p line)) (push line events))
           ((or (eq (gethash "isSidechain" line) t) (eq (gethash "isMeta" line) t)))
           (t
            (pcase (gethash "type" line)
              ((and "user" (guard (eq (gethash "isCompactSummary" line) t)))
               (emit (list :type 'compacted :text (romacs-agent--text-of (gethash "content" (gethash "message" line)))) at))
              ("user"
               (let ((batch (romacs-agent-claude-history--user line turn)))
                 (pcase (plist-get (car batch) :type)
                   ('done (setq turn nil))
                   ((or 'meta 'arrival) (close) (setq turn (gethash "timestamp" line))))
                 (dolist (event batch) (emit event at))))
              ("assistant"
               (let* ((message (gethash "message" line))
                      (name (gethash "model" message))
                      (parent (romacs-agent--value (gethash "parent_tool_use_id" line))))
                 (when (and (stringp name) (not (equal name model)) (not (string-prefix-p "<" name)))
                   (setq model name)
                   (push (list :type 'meta :model name) events))
                 (dolist (event (romacs-agent--claude-message-events message parent nil)) (emit event at)))))
            (setq last (or (gethash "timestamp" line) last))))))
      (unless below (close t)))
    (nreverse events)))

(defun romacs-agent-claude-history--page-events (items above below)
  "A page's ITEMS (`romacs--harness-log-fill') as chat events: its lines read
as `romacs-agent-claude-history--events' reads a transcript's, ABOVE and
BELOW as it takes them, with a seam before a line that goes on from an
earlier point, and a record too long to show, as rows between them.  A
compaction's seam draws nothing: its summary's line says it."
  (romacs-agent-claude-history--events
   (delq nil (mapcar (lambda (item)
                       (pcase item
                         (`(line ,seg ,off ,text)
                          (when-let* ((table (romacs-agent-transcript-parse text)))
                            (cons (cons seg off) table)))
                         (`(seam ,seg ,off earlier) (list :type 'seam :at (cons seg off)))
                         (`(large ,seg ,off ,bytes) (list :type 'large :bytes bytes :at (cons seg off)))))
                     items))
   above below))

(provide 'romacs-agent-claude-history)
;;; romacs-agent-claude-history.el ends here
