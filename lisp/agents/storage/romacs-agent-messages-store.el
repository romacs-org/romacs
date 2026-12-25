;;; romacs-agent-messages-store.el --- Recent correspondence in a worker  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; One bounded batch per connection.  Only an admission creates a row.
;; A late dequeue (even after restart) can settle a queued row once.

;;; Code:

(require 'cl-lib)

(defun romacs-agent-messages-store--open (directory)
  "Open the private database in DIRECTORY under the existing agent root."
  (unless (file-directory-p directory) (make-directory directory))
  (set-file-modes directory #o700)
  (let* ((file (expand-file-name "messages.sqlite" directory))
         (db (or (sqlite-open file) (error "Cannot open message log"))))
    (condition-case err
        (progn
          (set-file-modes file #o600)
          (sqlite-execute db "PRAGMA busy_timeout = 250")
          (sqlite-execute db "PRAGMA secure_delete = ON")
          db)
      (error (sqlite-close db) (signal (car err) (cdr err))))))

(defun romacs-agent-messages-store--write (db batch cutoff)
  "Apply BATCH in order and prune DB before CUTOFF, including on first use."
  (sqlite-execute db "BEGIN IMMEDIATE")
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS messages (
    id TEXT PRIMARY KEY, sent REAL NOT NULL, sender TEXT, recipient TEXT,
    kind TEXT, author INTEGER, reply TEXT, body TEXT, state TEXT)")
  (sqlite-execute db "CREATE INDEX IF NOT EXISTS recent ON messages(sent, id)")
  (sqlite-execute db "CREATE INDEX IF NOT EXISTS by_kind ON messages(kind, sent, id)")
  (dolist (entry batch)
    (if (= (length entry) 2)
        (sqlite-execute db "UPDATE messages SET state=? WHERE id=? AND state='queued'" entry)
      (sqlite-execute db "INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?)
                          ON CONFLICT(id) DO NOTHING" entry)))
  (sqlite-execute db "DELETE FROM messages WHERE sent < ?" (vector cutoff))
  (sqlite-execute db "COMMIT"))

(defun romacs-agent-messages-store--read (db cutoff query)
  "Return one page from DB since CUTOFF matching QUERY, plus one lookahead."
  (pcase-let* ((`(,kind ,session ,since ,contains ,cursor ,id ,offset ,limit) query)
               (statement
                (sqlite-select
                 db (concat "SELECT id, sent, sender, recipient, kind, author, reply, state,
                                    substr(body, ?1, ?2), length(body)
                             FROM messages WHERE sent >= ?3"
                            (when kind " AND kind = ?4")
                            " AND (?5 IS NULL OR sender = ?5 OR recipient = ?5)"
                            " AND (?6 IS NULL OR instr(body, ?6))"
                            (when cursor " AND (sent,id) < (SELECT sent,id FROM messages WHERE id=?7)")
                            " AND (?8 IS NULL OR id = ?8) ORDER BY sent DESC, id DESC LIMIT ?9")
                 (vector (1+ offset) (if id 8192 1024) (max cutoff since)
                         kind session contains cursor id (1+ limit)) 'set))
               (rows nil) (row nil))
    (unwind-protect
        (while (setq row (sqlite-next statement)) (push row rows))
      (sqlite-finalize statement))
    (nreverse rows)))

(defun romacs-agent-messages-store-run (directory batch query)
  "Flush BATCH before answering QUERY in DIRECTORY, in a worker VM."
  (let ((cutoff (- (float-time) (* 7 86400))))
    (when (or batch (file-directory-p directory))
      (let ((db (romacs-agent-messages-store--open directory)))
        (unwind-protect
            (progn
              (romacs-agent-messages-store--write db batch cutoff)
              (when query (romacs-agent-messages-store--read db cutoff query)))
          (sqlite-close db))))))

(provide 'romacs-agent-messages-store)
;;; romacs-agent-messages-store.el ends here
