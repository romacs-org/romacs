;;; romacs-agent-research-search.el --- Project research pages  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The store supplies a synchronized project database in the worker.
;; Stream newest first and match in Lisp for Unicode case folding.

;;; Code:

(require 'subr-x)
(require 'romacs-agent-research-store)

(defconst romacs-agent-research-search--page-bytes 2048)

(defun romacs-agent-research-search--check-fields (request fields)
  "Require each key of REQUEST to appear just once and belong to FIELDS."
  (while request
    (let ((key (pop request)))
      (unless (and request (memq key fields))
        (user-error "Invalid research request fields"))
      (setq fields (remq key fields))
      (pop request))))

(defun romacs-agent-research-search--check-id (id)
  "Require a lowercase hexadecimal research ID."
  (let ((case-fold-search nil))
    (unless (and (stringp id) (= (length id) 64)
                 (string-match-p "\\`[0-9a-f]+\\'" id))
      (user-error "Invalid research ID"))))

(defun romacs-agent-research-run (root cwd session harness request &optional view-project)
  "Run a research REQUEST for SESSION and HARNESS under ROOT in CWD's project.
Call in a worker.  Return a result plist or signal a user error for bad input."
  (unless (proper-list-p request)
    (user-error "Expected a research request"))
  (pcase (plist-get request :op)
    ("record" nil)
    ("search"
     (romacs-agent-research-search--check-fields request '(:op :query :cursor :history))
     (unless (stringp (plist-get request :query))
       (user-error "Expected a search string"))
     (when (plist-member request :cursor)
       (romacs-agent-research-search--check-id (plist-get request :cursor)))
     (when (and (plist-member request :history) (not (eq t (plist-get request :history))))
       (user-error "Expected history to be true or omitted")))
    ((or "read" "lookup")
     (romacs-agent-research-search--check-fields request '(:op :id :offset))
     (romacs-agent-research-search--check-id (plist-get request :id))
     (when (and (plist-member request :offset) (not (natnump (plist-get request :offset))))
       (user-error "Expected a nonnegative character offset")))
    (_ (user-error "Unknown research operation")))
  (if (equal (plist-get request :op) "lookup")
      (let ((project (unless (eq view-project t) view-project)))
        (when project (romacs-agent-research-search--check-id project))
        (romacs-agent-research-search--lookup root request project))
    (let ((page (romacs-agent-research-store root cwd session harness request
                                             #'romacs-agent-research-search--query view-project)))
      (if (equal (plist-get request :op) "record")
          (append page (list :link (concat "research:" (plist-get page :id))))
        page))))

(defun romacs-agent-research-search--lookup (root request project)
  "Page a verified record under ROOT for REQUEST, pinned to PROJECT if known."
  (let* ((id (plist-get request :id))
         (entry (romacs-agent-research-store-find root id project))
         (metadata (cl-loop for key in '(:project :id :kind :session :harness :time :supersedes :supersededBy)
                            for value = (plist-get entry key) when value append (list key value))))
    (romacs-agent-research-search--page
     (append (list :link (concat "research:" id)) metadata)
     (concat (plist-get entry :text) "\n\nEvidence\n" (plist-get entry :evidence))
     (or (plist-get request :offset) 0))))

(defun romacs-agent-research-search--query (db request)
  "Return one result page from DB for a validated REQUEST."
  (if (equal (plist-get request :op) "search")
      (romacs-agent-research-search--search
       db (regexp-quote (plist-get request :query))
       (plist-get request :cursor) (plist-get request :history))
    (romacs-agent-research-search--read
     db (plist-get request :id) (or (plist-get request :offset) 0))))

(defun romacs-agent-research-search--match (pattern text evidence)
  "Return (FIELD . POSITION) for the first match of PATTERN in TEXT or EVIDENCE."
  (let ((case-fold-search t))
    (or (when-let* ((at (string-match-p pattern text))) (cons text at))
        (when-let* ((at (string-match-p pattern evidence))) (cons evidence at)))))

(defun romacs-agent-research-search--excerpt (text match)
  "Return context around MATCH, or the start of TEXT for a historical hit."
  (let ((field (or (car match) text))
        (start (max 0 (- (or (cdr match) 0) 40))))
    (substring field start (min (length field) (+ start 200)))))

(defun romacs-agent-research-search--prior-match (db prior pattern)
  "Walk back from PRIOR in DB to the newest entry matching PATTERN."
  (let (matched)
    (while (and prior (not matched))
      (pcase-let ((`(,text ,evidence ,previous)
                   (car (sqlite-select db "SELECT text,evidence,supersedes FROM entries WHERE id=?"
                                       (list prior)))))
        (if (romacs-agent-research-search--match pattern text evidence)
            (setq matched prior)
          (setq prior previous))))
    matched))

(defun romacs-agent-research-search--hit (db row pattern)
  "Return ROW's item if it or a predecessor in DB matches PATTERN."
  (pcase-let* ((`(,id ,kind ,text ,evidence ,successor ,prior) row)
               (match (romacs-agent-research-search--match pattern text evidence))
               (source (and (not match) prior
                            (romacs-agent-research-search--prior-match db prior pattern))))
    (when (or match source)
      (append (list :id id :link (concat "research:" id) :kind kind
                    :excerpt (romacs-agent-research-search--excerpt text match))
              (when source (list :matchedId source))
              (when successor (list :supersededBy successor))))))

(defun romacs-agent-research-search--search (db pattern cursor history)
  "Stream matches for PATTERN from DB, resuming after CURSOR within HISTORY."
  (let ((rows (sqlite-select
               db (concat "SELECT e.id,e.kind,e.text,e.evidence,s.id,"
                          (if history "NULL" "e.supersedes")
                          " FROM entries e
                           LEFT JOIN entries s ON s.supersedes=e.id WHERE "
                          (if history "1" "s.id IS NULL")
                          (when cursor " AND e.seq <= (SELECT seq FROM entries WHERE id=?)")
                          " ORDER BY e.seq DESC")
               (when cursor (list cursor)) 'set)))
    (unwind-protect
        (progn
          (when cursor
            (let ((row (sqlite-next rows)))
              (unless (and (equal (car row) cursor)
                           (romacs-agent-research-search--hit db row pattern))
                (user-error "Invalid or stale research cursor"))))
          (romacs-agent-research-search--matches db rows pattern))
      (sqlite-finalize rows))))

(defun romacs-agent-research-search--matches (db rows pattern)
  "Page matching ROWS from DB for PATTERN, reserving room for a continuation.
A 200-character excerpt fits even at six JSON bytes per character."
  (let ((items []) row more cursor)
    (while (and (not more) (setq row (sqlite-next rows)))
      (when-let* ((item (romacs-agent-research-search--hit db row pattern)))
        (let* ((next (vconcat items (list item)))
               (page (list :items next :cursor (car row))))
          (if (<= (string-bytes (json-serialize page)) romacs-agent-research-search--page-bytes)
              (setq items next cursor (car row))
            (setq more t)))))
    (if more (list :items items :cursor cursor) (list :items items))))

(defun romacs-agent-research-search--read (db id offset)
  "Return the page starting at character OFFSET of entry ID in DB."
  (let ((row (car (sqlite-select
                   db "SELECT e.kind,e.session,e.harness,e.time,e.text,e.evidence,
                              e.supersedes,s.id FROM entries e
                       LEFT JOIN entries s ON s.supersedes=e.id WHERE e.id=?" (list id)))))
    (unless row (user-error "Unknown research ID"))
    (pcase-let ((`(,kind ,session ,harness ,time ,text ,evidence ,previous ,next) row))
      (romacs-agent-research-search--page
       (append (list :id id :link (concat "research:" id) :kind kind :session session :harness harness :time time)
               (when previous (list :supersedes previous))
               (when next (list :supersededBy next)))
       (concat text "\n\nEvidence\n" evidence) offset))))

(defun romacs-agent-research-search--page (metadata body offset)
  "Fit a nonempty slice of BODY from OFFSET with METADATA in one JSON page."
  (when (>= offset (length body)) (user-error "Offset outside research entry"))
  (let ((low (1+ offset))
        (high (min (length body) (+ offset romacs-agent-research-search--page-bytes)))
        result)
    (while (<= low high)
      ;; Dropping nextOffset can make the complete tail smaller than a prefix.
      (let* ((end (if (= high (length body)) high (/ (+ low high) 2)))
             (page (append metadata (list :text (substring body offset end))
                           (when (< end (length body)) (list :nextOffset end)))))
        (if (<= (string-bytes (json-serialize page)) romacs-agent-research-search--page-bytes)
            (setq result page low (1+ end))
          (setq high (1- end)))))
    (or result (user-error "Research metadata exceeds page size"))))

(provide 'romacs-agent-research-search)
;;; romacs-agent-research-search.el ends here
