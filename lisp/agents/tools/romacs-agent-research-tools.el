;;; romacs-agent-research-tools.el --- Project research for agent sessions -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Obtain project scope from the caller and check it again on delivery.
;; The same worker accepts requests from the interactive journal.

;;; Code:

(require 'romacs-mcp)
(require 'romacs-link)
(require 'romacs-agent-relay)
(require 'romacs-agent-research)

(defun romacs-agent-research-instructions (_directory)
  "Offer journal guidance via `romacs-agent-directory-functions' when enabled."
  '(:note "For project research, use romacs_research_search and romacs_research_read. \
Verify conclusions against current code. Use romacs_research_record with a fresh requestId for each \
independent result. Cite evidence and use supersedes to correct obsolete conclusions."))

(defun romacs-agent-research-tools--submit (request)
  "Submit REQUEST for the calling relay's loaded session only."
  (let* ((id (romacs-agent-tools--caller))
         (session (and id (romacs-agent-loaded id)))
         (cwd (and session (romacs-agent-cwd session)))
         (harness (and session (romacs-agent-harness session)))
         cancel)
    (unless (and cwd harness)
      (user-error "Project research requires a loaded agent session"))
    (romacs-mcp-defer-callback
     nil
     (lambda (resolve reject)
       (setq cancel (romacs-agent-research-submit
                     cwd id (symbol-name harness) request
                     (lambda (result error)
                       (if error (funcall reject error) (funcall resolve result))))))
     (lambda () (when cancel (funcall cancel)))
     (lambda ()
       (unless (and (eq session (romacs-agent-loaded id))
                    (equal cwd (romacs-agent-cwd session))
                    (eq harness (romacs-agent-harness session)))
         (user-error "Research session or directory changed"))))))

(defun romacs-agent-research-tools--search (args)
  (let ((history (gethash "history" args :false))
        (cursor (gethash "cursor" args)))
    (unless (memq history '(t :false)) (user-error "history must be boolean"))
    (romacs-agent-research-tools--submit
     (append (list :op "search" :query (gethash "query" args))
             (and cursor (list :cursor cursor))
             (and (eq history t) '(:history t))))))

(defun romacs-agent-research-tools--read (args)
  (let* ((offset (gethash "offset" args))
         (id (gethash "id" args))
         (path (romacs-link-path "research" id)))
    (romacs-agent-research-tools--submit
     (append (list :op (if path "lookup" "read") :id (or path id))
             (and offset (list :offset offset))))))

(defun romacs-agent-research-tools--record (args)
  (let ((supersedes (gethash "supersedes" args))
        (request (gethash "requestId" args)))
    (romacs-agent-research-tools--submit
     (append (list :op "record" :kind (gethash "kind" args)
                   :text (gethash "text" args) :evidence (gethash "evidence" args))
             (and request (list :requestId request))
             (and supersedes (list :supersedes supersedes))))))

(romacs-mcp-register-instance-tool "romacs_research_search"
  "Search your session's project journal, newest first. Match query literally in text or evidence, \
ignoring case, or browse with an empty query. Pass cursor for the next page, history true to include \
superseded entries. Current hits can match an earlier version (matchedId). Read either id with \
romacs_research_read. Search the bare ID for references. Cite outside journals with link."
  '(("query" . "string") ("cursor" . "string") ("history" . "boolean")) '("query")
  #'romacs-agent-research-tools--search (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "romacs_research_read"
  "Read a project journal entry and its evidence by id or research: link (any project). Pass nextOffset as offset (characters from zero) \
to continue. Check supersededBy. Cite outside journals with link."
  '(("id" . "string") ("offset" . "integer")) '("id")
  #'romacs-agent-research-tools--read (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "romacs_research_record"
  "Record a finding, decision or failure in your session's project journal. Supply text and evidence \
(revision, scope, method and references as applicable), each nonblank and at most 16384 UTF-8 bytes. \
Omit private transcripts. To correct an entry, give its id as supersedes. Use a unique \
requestId (1-128 ASCII letters, digits or ._:-) and reuse it only to retry the same record. \
Omitting it creates an independent record. Cite with [[id:ID]] here, link elsewhere."
  `(("kind" . ,(romacs-mcp--object "type" "string" "enum" ["finding" "decision" "failure"]))
    ("text" . "string") ("evidence" . "string") ("supersedes" . "string") ("requestId" . "string"))
  '("kind" "text" "evidence") #'romacs-agent-research-tools--record)

(provide 'romacs-agent-research-tools)
;;; romacs-agent-research-tools.el ends here
