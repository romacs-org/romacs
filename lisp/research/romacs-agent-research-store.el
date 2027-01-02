;;; romacs-agent-research-store.el --- Project research records  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Numbered Org files are the journal.  Linking the complete file into
;; place publishes a record.  The SQLite transaction serializes publishers
;; and indexes a contiguous prefix.  After an interrupted commit, the next
;; writer imports the tail before deciding whether a request is a retry.

;;; Code:

(require 'parse-time)
(require 'romacs-agent-project)
(require 'romacs-agent-research-org)
(require 'romacs-agent-research-project)

(defun romacs-agent-research-store--project (cwd)
  (let ((project (and (stringp cwd) (file-name-absolute-p cwd)
                      (not (file-remote-p cwd))
                      (romacs-agent-project-of (file-truename cwd)))))
    (unless (and project (not (file-remote-p project)) (file-directory-p project))
      (user-error "Research requires an existing local project"))
    (file-truename project)))

(defconst romacs-agent-research-store--nonblank
  "[^\u0009-\u000d \u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]"
  "Match a character outside Unicode White_Space, independent of buffer syntax.")

(defun romacs-agent-research-store--string (value field limit)
  (unless (and (stringp value) (<= (string-bytes value) limit)
               (string-match-p romacs-agent-research-store--nonblank value)
               (not (string-match-p (if (multibyte-string-p value)
                                        "[^\000-\ud7ff\ue000-\U0010ffff]"
                                      "[^\000-\177]") value)))
    (user-error "Research %s must be nonblank UTF-8 up to %d bytes" field limit))
  (substring-no-properties value))

(defun romacs-agent-research-store--check-request-id (key)
  (let ((case-fold-search nil))
    (unless (and (stringp key) (<= 1 (length key) 128)
                 (string-match-p "\\`[-A-Za-z0-9._:]+\\'" key))
      (user-error "Invalid research request ID"))))

(defun romacs-agent-research-store--automatic-id (seq)
  "Reserve a namespace outside caller keys for the locked journal sequence."
  (format "/%d" seq))

(defun romacs-agent-research-store--entry (project seq session harness time fields)
  "Build the same entry for a request or a replay of FIELDS."
  (let ((kind (plist-get fields :kind))
        (text (romacs-agent-research-store--string (plist-get fields :text) "text" 16384))
        (evidence (romacs-agent-research-store--string (plist-get fields :evidence) "evidence" 16384))
        (key (or (plist-get fields :requestId) (romacs-agent-research-store--automatic-id seq)))
        (prior (plist-get fields :supersedes))
        (case-fold-search nil))
    (unless (member kind '("finding" "decision" "failure"))
      (user-error "Research kind must be finding, decision or failure"))
    (when (and (plist-member fields :supersedes)
               (not (and (stringp prior) (string-match-p "\\`[0-9a-f]\\{64\\}\\'" prior))))
      (user-error "Invalid research correction ID"))
    (let ((entry (append (list :project project :seq seq :requestId key
                               :kind kind :text text :evidence evidence
                               :session (romacs-agent-research-store--string session "session" 128)
                               :harness (romacs-agent-research-store--string harness "harness" 128)
                               :time time)
                         (and prior (list :supersedes prior)))))
      (cons :id (cons (secure-hash 'sha256 (json-serialize entry)) entry)))))

(defun romacs-agent-research-store--file (directory seq)
  (expand-file-name (format "%012d.org" seq) directory))

(defun romacs-agent-research-store--bytes (entry)
  (encode-coding-string (romacs-agent-research-org-encode entry) 'utf-8-unix))

(defun romacs-agent-research-store--publish (directory entry)
  (let ((file (romacs-agent-research-store--file directory (plist-get entry :seq)))
        (bytes (romacs-agent-research-store--bytes entry))
        (coding-system-for-write 'no-conversion)
        (write-region-inhibit-fsync nil)
        (temporary (make-temp-file (expand-file-name ".entry-" directory))))
    (unwind-protect
        (progn
          (write-region bytes nil temporary nil 'silent)
          (add-name-to-file temporary file))
      (delete-file temporary))))

(put 'romacs-agent-research-store--publish 'romacs-lint-cost '(write . "publishes one research record"))

(defun romacs-agent-research-store--read (file project seq)
  "Accept only complete records in the writer's format for PROJECT and SEQ."
  (condition-case nil
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (unless (and (file-regular-p file) (not (file-symlink-p file))
                     (< (file-attribute-size (file-attributes file)) (* 256 1024)))
          (user-error "Invalid record file"))
        (insert-file-contents-literally file)
        (let* ((bytes (buffer-string))
               (fields (romacs-agent-research-org-decode (decode-coding-string bytes 'utf-8-unix)))
               (key (plist-get fields :requestId))
               (entry (romacs-agent-research-store--entry
                       project seq (plist-get fields :session) (plist-get fields :harness)
                       (plist-get fields :time) fields)))
          (unless (equal key (romacs-agent-research-store--automatic-id seq))
            (romacs-agent-research-store--check-request-id key))
          (let ((time (plist-get fields :time)))
            (unless (and (stringp time) (= (length time) 20)
                         (equal time (format-time-string "%FT%TZ" (parse-iso8601-time-string time) t)))
              (user-error "Invalid research timestamp")))
          (unless (equal bytes (romacs-agent-research-store--bytes entry))
            (user-error "Record mismatch"))
          entry))
    (error (user-error "Invalid research record %d" seq))))

(defun romacs-agent-research-store--hint (directory id)
  "Look up ID in DIRECTORY's optional read-only index."
  (let ((file (expand-file-name "index.sqlite" directory)))
    (when (and (not (file-symlink-p directory)) (not (file-symlink-p file))
               (file-regular-p file))
      (ignore-errors
        (when-let* ((db (sqlite-open file t)))
          (unwind-protect
              (car (sqlite-select db "SELECT e.seq,s.seq,(SELECT max(seq) FROM entries) FROM entries e
                         LEFT JOIN entries s ON s.supersedes=e.id WHERE e.id=?" (list id)))
            (sqlite-close db)))))))

(defun romacs-agent-research-store--candidate (directory project id)
  "Verify the index hint for ID against PROJECT's published files."
  (when-let* ((hint (romacs-agent-research-store--hint directory id))
              (seq (car hint))
              ((and (integerp seq) (> seq 0)))
              ;; An interrupted commit can leave a correction beyond the index.
              ((not (file-exists-p (romacs-agent-research-store--file directory (1+ (nth 2 hint))))))
              (entry (romacs-agent-research-store--read
                      (romacs-agent-research-store--file directory seq) project seq))
              ((equal id (plist-get entry :id))))
    (if-let* ((next (cadr hint)))
        (let ((successor (romacs-agent-research-store--read
                          (romacs-agent-research-store--file directory next) project next)))
          (when (equal id (plist-get successor :supersedes))
            (append entry (list :supersededBy (plist-get successor :id)))))
      entry)))

(defun romacs-agent-research-store--scan (directory project id)
  "Recover ID and its successor from PROJECT's files in DIRECTORY."
  (when (or (file-symlink-p directory)
            (directory-files directory nil "\\`[0-9]+\\.json\\'" t 1))
    (user-error "Invalid research journal"))
  (let ((seq 0) found next)
    (dolist (file (directory-files directory t "\\.org\\'"))
      (unless (equal file (romacs-agent-research-store--file directory (cl-incf seq)))
        (user-error "Incomplete research journal at record %d" seq))
      (let ((entry (romacs-agent-research-store--read file project seq)))
        (when (equal id (plist-get entry :id)) (setq found entry))
        (when (equal id (plist-get entry :supersedes)) (setq next (plist-get entry :id)))))
    (when found (append found (and next (list :supersededBy next))))))

(defun romacs-agent-research-store-find (root id project)
  "Find verified ID under ROOT, confined to PROJECT when given.
Try every index before scanning journals.  A damaged journal cannot
hide a valid hit elsewhere or turn an incomplete search into a miss."
  (let* ((case-fold-search nil)
         (inhibit-eol-conversion t)
         (projects (if project (list project)
                     (condition-case nil
                         (directory-files root nil "\\`[0-9a-f]\\{64\\}\\'" t)
                       (file-missing nil)
                       (file-error (user-error "Cannot access research root")))))
         failure)
    (catch 'found
      (dolist (lookup '(romacs-agent-research-store--candidate romacs-agent-research-store--scan))
        (dolist (name projects)
          (condition-case err
              (when-let* ((entry (funcall lookup (expand-file-name name root) name id)))
                (throw 'found entry))
            (error (setq failure (error-message-string err))))))
      (if failure (user-error "Cannot verify research journal: %s" failure)
        (user-error "Unknown research ID")))))

(defun romacs-agent-research-store--lookup (db id)
  "Return (ID SUCCESSOR) if ID exists in DB."
  (car (sqlite-select db "SELECT e.id, s.id FROM entries e
                           LEFT JOIN entries s ON s.supersedes=e.id WHERE e.id=?"
                      (vector id))))

(defun romacs-agent-research-store--index (db entry)
  (when-let* ((prior (plist-get entry :supersedes)))
    (let ((old (romacs-agent-research-store--lookup db prior)))
      (unless old (user-error "Unknown research record to correct"))
      (when (cadr old) (user-error "Research record already superseded"))))
  (sqlite-execute db "INSERT INTO entries VALUES (?,?,?,?,?,?,?,?,?,?)"
                  (mapcar (lambda (key) (plist-get entry key))
                          '(:seq :id :kind :text :evidence :session :harness :time :supersedes :requestId))))

(defun romacs-agent-research-store--sync (db directory project)
  "Index missing records and return the next available sequence number."
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS journal AS SELECT ? AS project" (vector project))
  (unless (equal (sqlite-select db "SELECT project FROM journal") (list (list project)))
    (user-error "Research index belongs to a different project"))
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS entries (
    seq INTEGER PRIMARY KEY, id TEXT UNIQUE, kind TEXT, text TEXT, evidence TEXT,
    session TEXT, harness TEXT, time TEXT, supersedes TEXT UNIQUE, request TEXT UNIQUE NOT NULL)")
  (let* ((last (caar (sqlite-select db "SELECT coalesce(max(seq),0) FROM entries")))
         (seq (1+ last))
         (file (romacs-agent-research-store--file directory seq)))
    (when (and (> last 0)
               (not (file-regular-p (romacs-agent-research-store--file directory last))))
      (user-error "Missing research record %d" last))
    (while (or (file-exists-p file) (file-symlink-p file))
      (romacs-agent-research-store--index db (romacs-agent-research-store--read file project seq))
      (setq seq (1+ seq) file (romacs-agent-research-store--file directory seq)))
    (when (and (zerop last) (directory-files directory nil "\\`[0-9]+\\.json\\'" t 1))
      (user-error "Unsupported JSON research journal"))
    ;; A restore must not silently truncate the journal at a missing file.
    (when (and (zerop last)
               (/= (1- seq) (length (directory-files directory nil "\\.org\\'" t))))
      (user-error "Incomplete research journal at record %d" seq))
    seq))

(defun romacs-agent-research-store--request (project seq session harness request)
  (let ((keys '(:op :kind :text :evidence :supersedes :requestId))
        (rest request))
    (while rest
      (let ((key (pop rest)))
        (unless (and rest (memq key keys))
          (user-error "Invalid research record fields"))
        (setq keys (remq key keys))
        (pop rest))))
  (when (plist-member request :requestId)
    (romacs-agent-research-store--check-request-id (plist-get request :requestId)))
  (romacs-agent-research-store--entry project seq session harness
                                      (format-time-string "%FT%TZ" nil t) request))

(defun romacs-agent-research-store--record (db directory entry)
  (let ((row (car (sqlite-select
                   db "SELECT e.id,s.id,e.kind,e.text,e.evidence,e.supersedes FROM entries e
                       LEFT JOIN entries s ON s.supersedes=e.id WHERE e.request=?"
                   (vector (plist-get entry :requestId))))))
    (if row
        (progn
          (unless (equal (cddr row) (mapcar (lambda (key) (plist-get entry key))
                                            '(:kind :text :evidence :supersedes)))
            (user-error "Research request ID already used for a different record"))
          (append (list :id (car row)) (when (cadr row) (list :supersededBy (cadr row)))))
      (romacs-agent-research-store--index db entry)
      (romacs-agent-research-store--publish directory entry)
      (list :id (plist-get entry :id)))))

(defun romacs-agent-research-store (root cwd session harness request query-fn &optional view-project)
  "Run research REQUEST for SESSION and HARNESS in CWD's project under ROOT.
VIEW-PROJECT is the first search’s ID, t to bind, or nil for API calls.
Supply :requestId before the first write to retry the same payload
across sessions.  Omitting it records a new entry on every call.
For reads call QUERY-FN with the synchronized SQLite database and REQUEST.
Run in a worker.  Return the query result or the recorded ID and successor."
  (condition-case nil
      (let* ((checkout (romacs-agent-research-store--project cwd))
             (directory (romacs-agent-research-project-directory root checkout))
             (project (file-name-nondirectory (directory-file-name directory)))
             (file (expand-file-name "index.sqlite" directory))
             (record (equal (plist-get request :op) "record"))
             (inhibit-eol-conversion t))
        (when (and view-project (not (equal project view-project))
                   (not (and (eq view-project t) (equal (plist-get request :op) "search"))))
          (user-error "Research project changed. Close this journal and reopen it"))
        (when (or (file-symlink-p directory) (file-symlink-p file))
          (user-error "Unexpected link in research journal"))
        (make-directory directory t)
        (set-file-modes directory #o700)
        (let ((db (or (sqlite-open file) (user-error "Cannot open research index"))))
          (unwind-protect
              (progn
                (set-file-modes file #o600)
                (sqlite-execute db "PRAGMA busy_timeout = 250")
                ;; Resolve reader contention before publishing an irrevocable file.
                (sqlite-execute db (if record "BEGIN EXCLUSIVE" "BEGIN IMMEDIATE"))
                (let* ((seq (romacs-agent-research-store--sync db directory project))
                       (entry (and record
                                   (romacs-agent-research-store--request project seq session harness request)))
                       (result (and entry (romacs-agent-research-store--record db directory entry))))
                  (sqlite-execute db "COMMIT")
                  (let ((page (or result (funcall query-fn db request))))
                    (if (eq view-project t) (cons :project (cons project page)) page))))
            (sqlite-close db))))
    (sqlite-locked-error (user-error "Research journal busy, retry"))
    (sqlite-error (user-error "Cannot update research index"))
    (file-error (user-error "Cannot access research journal"))))

(provide 'romacs-agent-research-store)
;;; romacs-agent-research-store.el ends here
