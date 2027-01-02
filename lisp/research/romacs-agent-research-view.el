;;; romacs-agent-research-view.el --- Project research journal  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Browse a project from its directory.  Edits publish a correction
;; while keeping both the earlier evidence and a link to its successor.

;;; Code:

(autoload 'romacs-link-copy "romacs-link-commands" nil t)
(autoload 'romacs-link-backlinks "romacs-link-commands" nil t)
(require 'subr-x)
(require 'romacs-agent-research)
(require 'romacs-agent-research-org)
(require 'romacs-view-keys)
(require 'romacs-list)

(defvar-local romacs-agent-research-view--cwd nil)
(defvar-local romacs-agent-research-view--project t "Initial search binds the journal ID.")
(defvar-local romacs-agent-research-view--search '(:op "search" :query ""))
(defvar-local romacs-agent-research-view--page nil)
(defvar-local romacs-agent-research-view--pending nil "Outstanding (REQUEST . CANCEL).")
(defvar-local romacs-agent-research-view--retry nil "Failed journal lookup to repeat on refresh.")
(defvar-local romacs-agent-research-view--draft nil "Last unsaved record request.")
(defvar-local romacs-agent-research-view--status nil "What the header says before the keys: a wait or a failure.")
(defvar-local romacs-agent-research-view--commands nil "The commands whose keys the header names, for the page shown.")

(defun romacs-agent-research-view--link (id label)
  (propertize label 'romacs-research-id id 'face 'link 'help-echo id))

(defun romacs-agent-research-view--linkify (text)
  "Propertize Org `[[id:HEX]]' links and global research links or bare IDs in TEXT."
  (let ((case-fold-search nil))
    (replace-regexp-in-string
     (concat romacs-agent-research-org-link-regexp "\\|\\b\\(?:research:\\)?[0-9a-f]\\{64\\}\\b")
     (lambda (match)
       (if (string-match romacs-agent-research-org-link-regexp match)
           (let* ((id (match-string 1 match))
                  (label (or (match-string 2 match) (concat "id:" (substring id 0 10)))))
             (propertize (romacs-agent-research-view--link id match) 'display label))
         (romacs-agent-research-view--link match match)))
     text t t)))

(defun romacs-agent-research-view--row (item)
  (let* ((id (plist-get item :id))
         (matched (plist-get item :matchedId)))
    (concat (propertize
             (concat (romacs-agent-research-view--link id (substring id 0 10))
                     (format "  %-8s  " (plist-get item :kind))
                     (when (plist-get item :supersededBy)
                       (propertize "[superseded] " 'face 'warning)))
             'romacs-research-id id)
            (when matched
              (concat (romacs-agent-research-view--link
                       matched (format "[matched %s]" (substring matched 0 10)))
                      (propertize " " 'romacs-research-id id)))
            (propertize
             (replace-regexp-in-string "[\n\r]+" " " (plist-get item :excerpt))
             'romacs-research-id id))))

(defun romacs-agent-research-link-here ()
  "Cite the displayed entry or the result row containing point."
  (when (derived-mode-p 'romacs-agent-research-mode)
    (let* ((page romacs-agent-research-view--page)
           (id (get-text-property (pos-bol) 'romacs-research-id))
           (item (if (plist-get page :id) page
                   (seq-find (lambda (row) (equal (plist-get row :id) id))
                             (plist-get page :items)))))
      (when item
        (cons (concat "research:" (plist-get item :id))
              (truncate-string-to-width (or (plist-get item :excerpt) (plist-get item :text) "") 80 nil nil "…"))))))

(defun romacs-agent-research-view--entry (page)
  (let ((harness (plist-get page :harness))
        (session (plist-get page :session))
        (old (plist-get page :supersedes))
        (new (plist-get page :supersededBy)))
    (concat (propertize (plist-get page :kind) 'face 'bold)
            (propertize (format "  %s  %s\n%s\n" (plist-get page :time)
                                (if (equal harness session) harness (concat harness " / " session))
                                (plist-get page :id)) 'face 'shadow)
            (when new (romacs-agent-research-view--link new (concat "Superseded by " (substring new 0 10) "\n")))
            (when old (romacs-agent-research-view--link old (concat "Supersedes " (substring old 0 10) "\n")))
            "\n"
            (romacs-agent-research-view--linkify (plist-get page :text)))))

(defun romacs-agent-research-view--commands (page body)
  "The commands of use on PAGE, shown as BODY, with the header's words."
  (append (when (text-property-not-all 0 (length body) 'romacs-research-id nil body)
            '((romacs-agent-research-open . "open")))
          (when romacs-agent-research-view--cwd
            (if (plist-get page :id)
                (cons '(romacs-agent-research-back . "results")
                      (unless (plist-get page :supersededBy)
                        '((romacs-agent-research-amend . "amend"))))
              '((romacs-agent-research-filter . "search")
                (romacs-agent-research-history . "history")
                (romacs-agent-research-add . "add"))))))

(defun romacs-agent-research-view--header ()
  "The wait or the failure, if any, and the page's keys that fit after it."
  (romacs-view-keys-after (concat " " romacs-agent-research-view--status (and romacs-agent-research-view--status "  "))
                          romacs-agent-research-view--commands))

(defun romacs-agent-research-view--draw (page)
  (let* ((inhibit-read-only t)
         (entry (plist-get page :id))
         (items (plist-get page :items))
         (query (plist-get romacs-agent-research-view--search :query))
         (body (cond (entry (romacs-agent-research-view--entry page))
                     ((zerop (length items)) "No entries found.")
                     (t (mapconcat #'romacs-agent-research-view--row items "\n")))))
    (erase-buffer)
    (unless entry
      (insert (propertize (if (plist-get romacs-agent-research-view--search :history)
                              "Including history" "Current") 'face 'bold)
              (if (equal query "") "" (concat "  " query)) "\n"))
    (save-excursion (insert body "\n"))
    (setq romacs-agent-research-view--page page
          romacs-agent-research-view--commands (romacs-agent-research-view--commands page body))
    (setq-local truncate-lines (not entry))
    (if entry
        (progn
          (kill-local-variable 'line-prefix)
          (kill-local-variable 'cursor-type))
      (romacs-list-inset (* 2 (frame-char-width)))
      (setq-local cursor-type nil))
    (romacs-list-highlight)
    (set-buffer-modified-p nil)))

(defun romacs-agent-research-view--receive (request result)
  (pcase (plist-get request :op)
    ("record"
     (setq romacs-agent-research-view--draft nil)
     (romacs-agent-research-view--request (list :op "read" :id (plist-get result :id))))
    ("search"
     (when (eq romacs-agent-research-view--project t)
       (setq romacs-agent-research-view--project (or (plist-get result :project) t)))
     ;; A page cursor belongs to Next only.  Back and refresh restart
     ;; the filter even if another writer has since corrected the cursor.
     (unless (plist-get request :cursor)
       (setq romacs-agent-research-view--search request))
     (romacs-agent-research-view--draw result))
    ((or "lookup" "read")
     (when (eq romacs-agent-research-view--project t)
       (setq romacs-agent-research-view--project (plist-get result :project)))
     (if-let* ((offset (plist-get request :offset)))
         (let ((text (concat (plist-get romacs-agent-research-view--page :text) (plist-get result :text))))
           (romacs-agent-research-view--draw (plist-put result :text text))
           (goto-char (+ (- (point-max) 1 (length text)) offset)))
       (romacs-agent-research-view--draw result)))))

(defun romacs-agent-research-view--cancel ()
  (let ((cancel (cdr romacs-agent-research-view--pending)))
    (setq romacs-agent-research-view--pending nil)
    (when cancel (funcall cancel))))

(defun romacs-agent-research-view--finish (buffer ticket result failure)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (eq ticket romacs-agent-research-view--pending)
        (setq romacs-agent-research-view--pending nil
              romacs-agent-research-view--status (and failure (propertize (string-replace "%" "%%" failure) 'face 'error)))
        (force-mode-line-update)
        (if failure
            (when (equal (plist-get (car ticket) :op) "lookup")
              (setq romacs-agent-research-view--retry (car ticket)))
          (romacs-agent-research-view--receive (car ticket) result))))))

(defun romacs-agent-research-view--check-idle ()
  (when (equal (plist-get (car romacs-agent-research-view--pending) :op) "record")
    (user-error "Saving journal entry")))

(defun romacs-agent-research-view--request (request)
  (romacs-agent-research-view--check-idle)
  (unless romacs-agent-research-view--cwd
    (unless (member (plist-get request :op) '("read" "lookup"))
      (user-error "Open a project journal to search or record"))
    (setq request (plist-put (copy-sequence request) :op "lookup")))
  (romacs-agent-research-view--cancel)
  (let ((buffer (current-buffer))
        (ticket (cons request nil)))
    (setq romacs-agent-research-view--retry nil
          romacs-agent-research-view--pending ticket
          romacs-agent-research-view--status (if (equal (plist-get request :op) "record") "Saving…" "Loading…"))
    (condition-case err
        (setcdr ticket
                (romacs-agent-research-submit
                 romacs-agent-research-view--cwd "human" "human" request
                 (lambda (result failure)
                   (romacs-agent-research-view--finish buffer ticket result failure))
                 romacs-agent-research-view--project))
      (error
       (setq romacs-agent-research-view--pending nil romacs-agent-research-view--status nil)
       (signal (car err) (cdr err))))))

(defun romacs-agent-research-filter (query)
  "Search for literal QUERY in entries and evidence.  Empty browses all."
  (interactive (list (read-string "Search journal: " nil t)) romacs-agent-research-mode)
  (romacs-agent-research-view--request
   (append (list :op "search" :query query)
           (when (plist-get romacs-agent-research-view--search :history) '(:history t)))))

(defun romacs-agent-research-history ()
  "Toggle inclusion of superseded entries in the search."
  (interactive nil romacs-agent-research-mode)
  (romacs-agent-research-view--request
   (append (list :op "search" :query (plist-get romacs-agent-research-view--search :query))
           (unless (plist-get romacs-agent-research-view--search :history) '(:history t)))))

(defun romacs-agent-research-back ()
  "Return to the first page of the last search."
  (interactive nil romacs-agent-research-mode)
  (romacs-agent-research-view--request romacs-agent-research-view--search))

(defun romacs-agent-research-refresh ()
  "Reload the current entry or restart the search."
  (interactive nil romacs-agent-research-mode)
  (cond (romacs-agent-research-view--retry
         (romacs-agent-research-view--request romacs-agent-research-view--retry))
        ((plist-get romacs-agent-research-view--page :id)
         (romacs-agent-research-view--request (list :op "read" :id (plist-get romacs-agent-research-view--page :id))))
        (t (romacs-agent-research-back))))

(defun romacs-agent-research-next ()
  "Fetch more results or continue reading this entry."
  (interactive nil romacs-agent-research-mode)
  (let ((page romacs-agent-research-view--page))
    (cond
     ((plist-get page :cursor)
      (romacs-agent-research-view--request
       (plist-put (copy-sequence romacs-agent-research-view--search) :cursor (plist-get page :cursor))))
     ((plist-get page :nextOffset)
      (romacs-agent-research-view--request
       (list :op "read" :id (plist-get page :id) :offset (plist-get page :nextOffset))))
     (t (user-error "No more pages")))))

(defun romacs-agent-research-open ()
  "Read the entry or follow the journal reference at point."
  (interactive nil romacs-agent-research-mode)
  (let ((id (get-text-property (point) 'romacs-research-id)))
    (unless id (user-error "No journal reference here"))
    (if (string-prefix-p "research:" id)
        (romacs-agent-research-follow (string-remove-prefix "research:" id))
      (romacs-agent-research-view--request (list :op "read" :id id)))))

(defun romacs-agent-research-view--same-payload-p (draft kind text evidence supersedes)
  "Return non-nil when DRAFT has the same payload and target."
  (and draft
       (equal (plist-get draft :kind) kind)
       (equal (plist-get draft :text) text)
       (equal (plist-get draft :evidence) evidence)
       (equal (plist-get draft :supersedes) supersedes)))

(defun romacs-agent-research-view--partial-draft (draft kind text supersedes)
  "Save TEXT into a draft, keeping prior evidence and key only if unchanged."
  (let* ((evidence (plist-get draft :evidence))
         (same (romacs-agent-research-view--same-payload-p
                draft kind text evidence supersedes)))
    (append (list :op "record" :kind kind :text text :evidence evidence)
            (when (and same (plist-get draft :requestId))
              (list :requestId (plist-get draft :requestId)))
            (when supersedes (list :supersedes supersedes)))))

(defun romacs-agent-research-view--record-request (draft kind text evidence supersedes new-id)
  "Build a record request, reusing DRAFT's `:requestId' only when unchanged."
  (let ((request-id (if (and (romacs-agent-research-view--same-payload-p
                              draft kind text evidence supersedes)
                             (plist-get draft :requestId))
                        (plist-get draft :requestId)
                      (funcall new-id))))
    (append (list :op "record" :kind kind :text text :evidence evidence
                  :requestId request-id)
            (when supersedes (list :supersedes supersedes)))))

(defun romacs-agent-research-view--recover (id)
  "Ask before moving unsaved work to a different target ID."
  (let* ((draft romacs-agent-research-view--draft)
         (prior (plist-get draft :supersedes)))
    (cond
     ((or (not draft) (equal prior id)) draft)
     ((and prior id
           (y-or-n-p (format "Reuse draft for %s to amend %s? "
                             (substring prior 0 10) (substring id 0 10)))) draft)
     ((y-or-n-p (romacs-icons-question 'delete "Discard the previous unsaved journal draft? ")) nil)
     (t (user-error "Journal draft retained")))))

(defun romacs-agent-research-view--uuid ()
  "Return a random version 4 UUID for a journal record request."
  (format "%04x%04x-%04x-4%03x-%04x-%04x%04x%04x"
          (random 65536) (random 65536) (random 65536) (random 4096)
          (logior #x8000 (random 16384)) (random 65536) (random 65536) (random 65536)))

(defun romacs-agent-research-view--record (entry)
  (romacs-agent-research-view--check-idle)
  (unless romacs-agent-research-view--cwd (user-error "Read-only research link"))
  (when (eq romacs-agent-research-view--project t)
    (user-error "Load the journal before recording"))
  (let* ((id (plist-get entry :id))
         (draft (romacs-agent-research-view--recover id))
         (kind (completing-read "Kind: " '("finding" "decision" "failure") nil t
                                nil nil (or (plist-get draft :kind) (plist-get entry :kind) "finding")))
         (text (read-string (if entry "Replacement: " "Entry: ") (plist-get draft :text) t)))
    ;; Keep the entered text even if the evidence prompt is quit.
    (unless (string-blank-p text)
      (setq romacs-agent-research-view--draft
            (romacs-agent-research-view--partial-draft draft kind text id)))
    (let ((evidence (read-string "Evidence (revision, scope, method, references): "
                                 (plist-get draft :evidence) t)))
      (when (or (string-blank-p text) (string-blank-p evidence))
        (user-error "Both entry and evidence are required"))
      (let ((request (romacs-agent-research-view--record-request
                      draft kind text evidence id #'romacs-agent-research-view--uuid)))
        (setq romacs-agent-research-view--draft request)
        (romacs-agent-research-view--request request)))))

(defun romacs-agent-research-add ()
  "Record a new entry with evidence."
  (interactive nil romacs-agent-research-mode)
  (romacs-agent-research-view--record nil))

(defun romacs-agent-research-amend ()
  "Record a correction with new evidence, retaining the open entry."
  (interactive nil romacs-agent-research-mode)
  (unless (plist-get romacs-agent-research-view--page :id)
    (user-error "Open an entry to amend it"))
  (when (plist-get romacs-agent-research-view--page :supersededBy)
    (user-error "Follow the correction to amend the current entry"))
  (romacs-agent-research-view--record romacs-agent-research-view--page))

(defvar-keymap romacs-agent-research-mode-map
  :doc "Keys for browsing and updating the project research journal."
  "RET" #'romacs-agent-research-open
  "/" #'romacs-agent-research-filter
  "h" #'romacs-agent-research-history
  "N" #'romacs-agent-research-next
  "b" #'romacs-agent-research-back
  "g" #'romacs-agent-research-refresh
  "n" #'next-line
  "p" #'previous-line
  "a" #'romacs-agent-research-add
  "e" #'romacs-agent-research-amend)

(define-derived-mode romacs-agent-research-mode special-mode "Research"
  "Browse project research, read evidence and record corrections.
\\{romacs-agent-research-mode-map}"
  :interactive nil
  (setq-local truncate-lines nil word-wrap t
              header-line-format '((:eval (romacs-agent-research-view--header))))
  (romacs-list-mark-cuts)
  (romacs-list-select-lines
   (lambda () (unless (plist-get romacs-agent-research-view--page :id)
                (get-text-property (point) 'romacs-research-id)))
   nil t)
  (add-hook 'kill-buffer-hook #'romacs-agent-research-view--cancel nil t)
  (add-hook 'change-major-mode-hook #'romacs-agent-research-view--cancel nil t))

(defun romacs-agent-research-follow (id)
  "Open research ID read-only, without binding it to a checkout."
  (switch-to-buffer (generate-new-buffer "*Research entry*"))
  (romacs-agent-research-mode)
  (romacs-agent-research-view--request (list :op "read" :id id)))

;;;###autoload
(defun romacs-agent-research ()
  "Browse the research journal for the project at `default-directory'."
  (interactive)
  (let* ((cwd default-directory)
         (name (format "*Research %s*" cwd))
         (existing (get-buffer name))
         (buffer (if (and existing (equal cwd (buffer-local-value 'romacs-agent-research-view--cwd existing)))
                     existing
                   (generate-new-buffer name))))
    (pop-to-buffer buffer)
    (with-current-buffer buffer
      (unless (derived-mode-p 'romacs-agent-research-mode)
        (romacs-agent-research-mode)
        (setq default-directory cwd romacs-agent-research-view--cwd cwd))
      (romacs-agent-research-view--request '(:op "search" :query "")))))

(provide 'romacs-agent-research-view)
;;; romacs-agent-research-view.el ends here
