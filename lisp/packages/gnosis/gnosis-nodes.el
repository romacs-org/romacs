;;; gnosis-nodes.el --- Node management  -*- lexical-binding: t; -*-
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>
;; Keywords: extensions

;;; Commentary:

;; Commands that find, create, link and delete nodes.
;; `gnosis-nodes-index' keeps the node tables in step with the files.

;;; Code:

(require 'romacs-link-commands)
(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'gnosis-org)
(require 'gnosis-db)
(require 'gnosis-sqlite)
(require 'gnosis-nodes-index)
(declare-function gnosis-journal-live-id-file "gnosis-journal")
(defvar gnosis-journal-file)
(defvar gnosis-journal-templates)

(defcustom gnosis-nodes-show-tags nil
  "Display tags with `gnosis-nodes-find'."
  :type 'boolean)

(defcustom gnosis-nodes-timestring "%Y%m%d%H%M%S"
  "Timestring used for the creation of node files.
When nil, filenames use just the title (e.g. \"my_title.org\")."
  :type '(choice (string :tag "Time format string")
		 (const :tag "Title only (no prefix)" nil)))

(defcustom gnosis-nodes-create-as-gpg nil
  "When non-nil, create all node files with a .gpg suffix."
  :type 'boolean)

(defcustom gnosis-nodes-templates
  (list (cons "Empty" (lambda () ""))
        (cons "Annotated"
              (lambda ()
                (concat "{*} Summary\n\n"
                        "{*} Notes\n\n"
                        "{*} References\n")))
        (cons "Reading"
              (lambda ()
                (let ((author (read-string "Author: ")))
                  (concat "{*} Key Ideas\n\n"
                          "{*} Quotes\n\n"
                          "{*} Notes\n"
                          (unless (string-empty-p author)
                            (format "\nAuthor: %s\n" author)))))))
  "Templates for nodes.
Template functions return strings.  Use \"{*}\" as a heading
placeholder; it will be expanded to org heading stars relative to
the insertion context.  \"{**}\" adds one extra level, \"{***}\"
adds two, etc."
  :type '(alist :key-type (string :tag "Name")
                :value-type (function :tag "Template Function")))

(defcustom gnosis-nodes-completing-read-func #'org-completing-read
  "Function to use for `completing-read' in node operations."
  :type 'function)

(defface gnosis-nodes-face-tags
  '((t :inherit font-lock-type-face))
  "Face for displaying tags with `gnosis-nodes-find'.")

;;; DB access wrappers

(defun gnosis-nodes--all-tags ()
  "Return all unique node tags from the junction table."
  (mapcar #'car
	  (gnosis-sqlite-select (gnosis--ensure-db)
				"SELECT DISTINCT tag FROM node_tag")))

;;; File operations

(defun gnosis-nodes--id-set (ids)
  "Return a hash-table set for IDS when large, or nil."
  (when (and ids (> (length ids) 16))
    (let ((tbl (make-hash-table :test #'equal)))
      (dolist (id ids tbl) (puthash id t tbl)))))

(defun gnosis-nodes-search-content (query &optional node-ids)
  "Search node files for QUERY and return enclosing node IDs.
When NODE-IDS is non-nil, return only IDs in that list."
  (unless (and (stringp query) (not (string-empty-p query)))
    (error "Search query must be a non-empty string"))
  (let ((allowed (gnosis-nodes--id-set node-ids))
        (seen (make-hash-table :test #'equal))
        (org-buf nil)
        matches)
    (unwind-protect
        (with-temp-buffer
          (let ((raw-buf (current-buffer)))
            (dolist (file (gnosis-nodes--files))
              (when (file-regular-p file)
                (with-current-buffer raw-buf
                  (let ((inhibit-modification-hooks t))
                    (erase-buffer)
                    (insert-file-contents file))
                  (goto-char (point-min))
                  (when (search-forward query nil t)
                    (unless (buffer-live-p org-buf)
                      (setq org-buf (generate-new-buffer " *gnosis-search-org*"))
                      (with-current-buffer org-buf
                        (let ((org-element-use-cache nil))
                          (delay-mode-hooks (org-mode)))
                        (setq-local org-element-use-cache nil)))
                    (with-current-buffer org-buf
                      (let ((inhibit-modification-hooks t))
                        (erase-buffer)
                        (insert-buffer-substring raw-buf))
                      (dolist (id (gnosis-org-matching-node-ids
                                   query (unless allowed node-ids)))
                        (when (and (or (null allowed) (gethash id allowed))
                                   (not (gethash id seen)))
                          (puthash id t seen)
                          (push id matches))))))))))
      (when (buffer-live-p org-buf)
        (kill-buffer org-buf)))
    (nreverse matches)))

(defun gnosis-nodes--deletion-state (file)
  "Return FILE's identity and raw byte digest for deletion confirmation.
Exclude access time, which reading FILE can change.  Retain symlink identity
as well as target bytes.  A missing file returns nil."
  (when-let* ((attributes (file-attributes file 'integer)))
    (setf (nth 4 attributes) nil)
    (list attributes
          (when (file-regular-p file)
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert-file-contents-literally file)
              (secure-hash 'sha256 (current-buffer)))))))

(defun gnosis-nodes--check-delete-ownership (file)
  "Validate retained index ownership before physically deleting FILE."
  (let* ((journal (gnosis-nodes--journal-indexed-file-p file))
         (ownership (gnosis-nodes--journal-ownership file nil journal)))
    (unless journal
      (gnosis-nodes--check-node-ownership file (cadr ownership) t))))

;;;###autoload
(defun gnosis-nodes-delete-file (&optional file)
  "Confirm and delete FILE and its node index, then close its buffer.
Default FILE to the current buffer's file.  Explicit FILE need not be
visited or current.  Other files and their buffers are not deleted.
If Emacs visits a journal through another name, delete from that buffer
instead; unlinking its alias would lose ownership needed for cleanup retry.
Filesystem deletion precedes the index transaction: these are not atomic.
A file error or quit before deletion leaves the index intact.  If the file
is gone but index cleanup fails, retain its buffer and report reconciliation
instructions.  Detach retained buffers from FILE so saving cannot silently
recreate it.  Calling again from that buffer or for the missing FILE
confirms index-only cleanup; a replacement file needs new confirmation.
Unresolved basename ownership refuses before physical deletion and
requires `gnosis-nodes-db-force-sync'."
  (interactive)
  (let* ((recovery (and (not file) (not (buffer-file-name))
                        gnosis-nodes--deleted-file))
         (target (or file (buffer-file-name) (car recovery)))
         (file (and target (expand-file-name target)))
         (recovery
          (or recovery
              (when-let* ((buffer (and file (gnosis-nodes--file-buffer file))))
                (with-current-buffer buffer
                  (and (not buffer-file-name) gnosis-nodes--deleted-file))))))
    (unless (and file
                 (or (file-in-directory-p file gnosis-nodes-dir)
                     (and recovery (equal file (car recovery)))
                     (gnosis-nodes--journal-indexed-file-p file)))
      (user-error "%s is not a gnosis node file" target))
    (when (file-directory-p file)
      (user-error "%s is a directory, not a node file" file))
    (let ((gnosis-db (gnosis--ensure-db))
          (exists (or (file-exists-p file) (file-symlink-p file)))
          (confirmed-state (gnosis-nodes--deletion-state file)))
      (when (and recovery (not (eq (cadr recovery) gnosis-db)))
        (user-error "Deletion recovery belongs to another database"))
      (when (memq gnosis-db gnosis-sqlite--transaction-dbs)
        (user-error "Cannot delete a node file inside a database transaction"))
      (when (y-or-n-p (romacs-icons-question 'delete (if exists (format "Delete file: %s? " file)
                                                      (format "File missing; reconcile index for %s? " file))))
        (unless (equal confirmed-state (gnosis-nodes--deletion-state file))
          (user-error "File changed; retry deletion of %s" file))
        ;; Retain source evidence for legacy ownership and recovery until the
        ;; index commits, including when FILE was not previously visited.
        (let* ((buffer (or (gnosis-nodes--file-buffer file)
                           (and exists (find-file-noselect file))))
               ;; Resolve aliases after file/Org callbacks, before unlinking
               ;; destroys physical identity.
               (journal-files
                (progn
                  (gnosis-nodes--check-delete-ownership file)
                  (when (and (gnosis-nodes--journal-indexed-file-p file)
                             buffer (buffer-file-name buffer)
                             (not (equal file (buffer-file-name buffer))))
                    (user-error "Journal is visited as %s; delete from that buffer"
                                (buffer-file-name buffer)))
                  (or (when (and (not exists) buffer)
                        (with-current-buffer buffer
                          (nth 2 gnosis-nodes--deleted-file)))
                      (when (gnosis-nodes--journal-indexed-file-p file)
                        (gnosis-nodes--journal-index-files file)))))
               (journal-rows
                (and journal-files
                     (gnosis-nodes-select '* 'journal
                                          `(in file ,(vconcat journal-files))))))
          (when (and (not exists) buffer)
            (with-current-buffer buffer
              (when (and (nth 2 gnosis-nodes--deleted-file)
                         (not (equal journal-rows (nth 3 gnosis-nodes--deleted-file))))
                (user-error "Journal index changed since deletion; sync surviving files"))))
          (unless (equal confirmed-state (gnosis-nodes--deletion-state file))
            (user-error "File changed; retry deletion of %s" file))
          (unwind-protect
              (condition-case err
                  (progn
                    (when exists (delete-file file))
                    (gnosis-nodes--delete-file
                     file nil (and journal-files (list journal-files journal-rows))))
                ((error quit)
                 (if (or (file-exists-p file) (file-symlink-p file))
                     (signal (car err) (cdr err))
                   (if (eq (car err) 'quit)
                       (progn
                         (message "File %s is gone; reconcile its index by retrying gnosis-nodes-delete-file" file)
                         (signal (car err) (cdr err)))
                     (error "File %s is gone; reconcile its index by retrying gnosis-nodes-delete-file: %s"
                            file (error-message-string err))))))
            (when (and (buffer-live-p buffer)
                       (eq buffer (gnosis-nodes--file-buffer file))
                       (not (or (file-exists-p file) (file-symlink-p file))))
              (with-current-buffer buffer
                (let ((inhibit-quit t)
                      (change-major-mode-with-file-name nil))
                  (when (buffer-file-name)
                    (set-visited-file-name nil t))
                  (setq gnosis-nodes--deleted-file
                        (append (list file gnosis-db)
                                (and journal-files
                                     (list journal-files journal-rows))))))))
          (if (and (buffer-live-p buffer)
                   (eq buffer (gnosis-nodes--file-buffer file))
                   (not (kill-buffer buffer)))
              (message "Deleted node file and index: %s; detached buffer retained" file)
            (message "Deleted node file and index: %s" file)))))))

;;; Find/create operations

(defun gnosis-nodes-find--tag-with-tag-prop (lst)
  "Combine each sublist of strings in LST into a single string."
  (mapcar (lambda (item)
            (let* ((title (car item))
                   (tags (cadr item))
                   (propertized-tags
		    (when tags
		      (let ((tag-list (if (stringp tags) (read tags) tags)))
			(when (and tag-list (not (equal tag-list '())))
                          (concat
                           (propertize "#" 'face 'gnosis-nodes-face-tags)
                           (propertize
                            (mapconcat #'identity tag-list "#")
                            'face 'gnosis-nodes-face-tags)))))))
              (if propertized-tags
                  (format "%s  %s" title propertized-tags)
		title)))
          lst))

(defun gnosis-nodes--free-file (title directory)
  "Choose an unused path in DIRECTORY, changing only the filename of TITLE."
  (let* ((journal (equal (file-name-as-directory (expand-file-name directory))
                         (file-name-as-directory (expand-file-name (gnosis-nodes--journal-dir)))))
         (safe (replace-regexp-in-string "[^[:alnum:] #_.-]" "_" title))
         (name (gnosis-org--create-name safe nil (and journal (bound-and-true-p gnosis-journal-as-gpg))
                                        gnosis-nodes-create-as-gpg gnosis-nodes-timestring))
         (stem (string-remove-suffix ".org" (string-remove-suffix ".gpg" name)))
         (suffix (substring name (length stem)))
         ;; Leave room for a numbered suffix and .org.gpg, even in UTF-8.
         (short (if (> (string-bytes stem) 230) (substring stem 0 57) stem))
         (base (file-name-concat directory (if (string-empty-p short) "Note" short)))
         (file (concat base suffix)) (n 1))
    (while (or (file-exists-p file) (file-symlink-p file) (get-file-buffer file))
      (setq file (format "%s-%d%s" base (cl-incf n) suffix)))
    file))

(defun gnosis-nodes--create-file (title &optional directory extras hidden)
  "Start a new note with TITLE and EXTRAS in DIRECTORY.
With HIDDEN, save it and return its root ID without selecting it.
Otherwise visit the new draft."
  (let* ((directory (or directory gnosis-nodes-dir))
         (file (gnosis-nodes--free-file title directory))
         (org-id-track-globally nil)
         buffer done)
    (make-directory directory t)
    (unwind-protect
        (progn
          (let ((new (find-file-noselect file)))
            (when (or (file-exists-p file) (file-symlink-p file))
              (user-error "Note name taken: %s" file))
            (setq buffer new))
          (with-current-buffer buffer
            (when (zerop (buffer-size))
              (insert (format "#+title: %s\n#+filetags: \n" title))
              (org-mode)
              (org-id-get-create)
              (when extras (insert (gnosis-org-expand-headings extras))))
            (gnosis-nodes-mode 1)
            (when hidden
              (goto-char (point-min))
              (let ((id (or (org-id-get) (user-error "Node %s has no root ID" title))))
                (save-buffer)
                (setq done id))))
          (or done (setq done (switch-to-buffer buffer))))
      (when (and (not done) (buffer-live-p buffer))
        (with-current-buffer buffer
          (set-buffer-modified-p nil)
          (kill-buffer buffer))
        (when (file-exists-p file) (delete-file file))))))

(defun gnosis-nodes-find--with-tags (&optional prompt entries)
  "Select a node title from tagged ENTRIES using PROMPT.
ENTRIES contains (TITLE TAGS) rows.  Preserve literal title text."
  (let* ((rows (or entries (gnosis-nodes-select '[title tags] 'nodes)))
         (candidates (cl-mapcar #'cons
                               (gnosis-nodes-find--tag-with-tag-prop rows)
                               (mapcar #'car rows)))
         (choice (funcall gnosis-nodes-completing-read-func
                          (or prompt "Select gnosis node: ")
                          (mapcar #'car candidates))))
    (or (cdr (assoc choice candidates)) choice)))

(defun gnosis-nodes--completion-candidates (rows &optional show-tags)
  "Return an alist of unique labels and IDs for ROWS.
ROWS contains (ID TITLE FILE TAGS) lists; TAGS may be omitted.
When SHOW-TAGS is non-nil, include tags in labels.  Distinguish duplicate
labels by file, then occurrence, reserving literal labels first."
  (let* ((labels (if show-tags
                     (gnosis-nodes-find--tag-with-tag-prop
                      (mapcar (lambda (row) (list (cadr row) (nth 3 row))) rows))
                   (mapcar #'cadr rows)))
         (counts (make-hash-table :test #'equal))
         (used (make-hash-table :test #'equal)))
    (dolist (label labels)
      (puthash label (1+ (gethash label counts 0)) counts)
      (puthash label t used))
    (cl-mapcar
     (lambda (row title)
       (cons (if (= 1 (gethash title counts)) title
               (let* ((base (format "%s — %s" title (nth 2 row)))
                      (label (cl-loop for n from 1
                                      for candidate = (if (= n 1) base
                                                        (format "%s <%d>" base n))
                                      unless (gethash candidate used)
                                      return candidate)))
                 (puthash label t used)
                 label))
             (car row)))
     rows labels)))

(defun gnosis-nodes--unique-title (title rows)
  "Return the unique row in ROWS whose title is TITLE, or nil.
Refuse ambiguous literal titles rather than selecting an arbitrary ID."
  (let ((matches (seq-filter (lambda (row) (equal title (cadr row))) rows)))
    (when (cdr matches)
      (user-error "Ambiguous node title %s; select a disambiguated label" title))
    (car matches)))

(defun gnosis-nodes--read-node (prompt rows &optional require-match)
  "Read a node with PROMPT, retaining the selected row from ROWS.
ROWS contains (ID TITLE FILE TAGS) lists.  Also accept a literal title
from ROWS for existing completion customizations.  Return (nil NEW-TITLE)
for unmatched input unless REQUIRE-MATCH is non-nil."
  (let* ((candidates (gnosis-nodes--completion-candidates rows gnosis-nodes-show-tags))
         (choice (funcall gnosis-nodes-completing-read-func
                          prompt (mapcar #'car candidates)))
         (id (cdr (assoc choice candidates))))
    (or (assoc id rows)
        (gnosis-nodes--unique-title choice rows)
        (if require-match (user-error "No node selected")
          (list nil choice)))))

(defun gnosis-nodes--find (prompt entries-with-tags entries)
  "PROMPT user to select from ENTRIES.
If `gnosis-nodes-show-tags' is non-nil, ENTRIES-WITH-TAGS will be used
instead."
  (let* ((entry (if gnosis-nodes-show-tags
                    (gnosis-nodes-find--with-tags
                     prompt entries-with-tags)
                  (funcall gnosis-nodes-completing-read-func
                           prompt entries))))
    entry))

;;;###autoload
(defun gnosis-nodes-find (&optional title file id directory templates)
  "Select a node by ID, or create a new FILE for an unmatched TITLE.
Use DIRECTORY and TEMPLATES for creation.  An explicit ID takes precedence
over TITLE and never creates a new node."
  (interactive)
  (gnosis-nodes-ensure-directories)
  (unless file (gnosis-nodes-refresh))
  (let* ((node (cond (id (car (gnosis-nodes-select
                              '[id title file tags] 'nodes `(= id ,id))))
                     (title (gnosis-nodes--unique-title
                             title (gnosis-nodes-select
                                    '[id title file tags] 'nodes `(= title ,title))))
                     (t (gnosis-nodes--read-node
                         "Select gnosis node: "
                         (gnosis-nodes-select '[id title file tags] 'nodes)))))
         (title (or (cadr node) title))
         (file (or file (nth 2 node)))
         (id (or id (car node)))
         (directory (or directory gnosis-nodes-dir))
         ;; The note can have moved since the caller or the prompt read FILE.
         (now (and id file (gnosis-nodes-path id))))
    (cond (now (gnosis-nodes-visit id now))
          ((and id (not file)) (user-error "No indexed file for node %s" id))
          ((null file)
           (gnosis-nodes--create-file
            title directory (gnosis-nodes-select-template
                             (or templates gnosis-nodes-templates))))
          ((file-exists-p (expand-file-name file directory))
           (gnosis-nodes-goto-id id))
          (t (error "File %s does not exist.  \
Try `gnosis-nodes-db-force-sync' to resolve this" file)))))

(defun gnosis-nodes--nodes-by-tag (tag)
  "Return all node IDs associated with TAG.
Uses the node-tag junction table for proper querying."
  (gnosis-nodes-select 'node-id 'node-tag `(= tag ,tag) t))

;;;###autoload
(defun gnosis-nodes-find-by-tag (&optional tag)
  "Find node under TAG."
  (interactive)
  (gnosis-nodes-refresh)
  (let* ((tag (or tag (funcall gnosis-nodes-completing-read-func
			       "Select tag: "
			       (gnosis-nodes--all-tags))))
	 (nodes-ids (gnosis-nodes--nodes-by-tag tag))
         (node (gnosis-nodes--read-node
                "Select node: "
                (gnosis-nodes-select '[id title file tags] 'nodes
                                     `(in id ,(vconcat nodes-ids))) t)))
    (gnosis-nodes-find (cadr node) (nth 2 node) (car node))))

(defun gnosis-nodes--journal-buffer-p ()
  "Return non-nil if current buffer is a journal file."
  (gnosis-nodes--journal-file-p buffer-file-name))

(defun gnosis-nodes-select-template (&optional templates)
  "Select and evaluate a template from TEMPLATES.
When TEMPLATES is nil, detect whether the current buffer is a
journal file and use `gnosis-journal-templates' or
`gnosis-nodes-templates' accordingly.

Template functions may use \"{*}\" as a heading placeholder.
The caller expands markers via `gnosis-org-expand-headings'.
\"{*}\" becomes the base level, \"{**}\" one level deeper, etc."
  (let* ((templates (or templates
                        (if (gnosis-nodes--journal-buffer-p)
                            gnosis-journal-templates
                          gnosis-nodes-templates)))
         (template (if (= (length templates) 1)
                       (cdar templates)
                     (cdr (assoc
			   (funcall
			    gnosis-nodes-completing-read-func
			    "Select template: "
			    (mapcar #'car templates))
                           templates)))))
    (unless (functionp template)
      (user-error
       "Template is not a valid function; \
check `gnosis-nodes-templates'"))
    (funcall template)))

;;;###autoload
(defun gnosis-nodes-insert-template ()
  "Insert a template at point with context-aware headings.
Detects whether the current buffer is a journal file and uses
the appropriate template list."
  (interactive)
  (insert (gnosis-org-expand-headings (gnosis-nodes-select-template))))

(defun gnosis-nodes-create-link (title &optional journal-p)
  "Save a note named TITLE without displaying it and return (LINK . TITLE).
With JOURNAL-P create a journal entry."
  (let ((dir (if journal-p (gnosis-nodes--journal-dir) gnosis-nodes-dir)))
    (cons (concat "id:" (gnosis-nodes--create-file title dir nil t)) title)))

(defun gnosis-nodes-pick-link (&optional journal-p arg initial)
  "Read or create a node starting with INITIAL and return (LINK . TITLE).
JOURNAL-P selects journal entries.  With ARG ask for a custom title."
  (gnosis-nodes-refresh)
  (let* ((table (if journal-p 'journal 'nodes))
         (node (minibuffer-with-setup-hook (lambda () (when initial (insert initial)))
                 (gnosis-nodes--read-node "Select gnosis node: "
                                          (gnosis-nodes-select '[id title file tags] table))))
         (id (car node))
         (title (cadr node))
         (desc (if arg (read-string "Description: ") title)))
    (cons (if id (concat "id:" id) (car (gnosis-nodes-create-link title journal-p))) desc)))

;;;###autoload
(defun gnosis-nodes-insert (arg &optional journal-p)
  "Insert a gnosis node link with its full indexed title as description.
If called with ARG, prompt for a custom description; an active region
supplies the description instead.  Preserve the insertion origin.
If JOURNAL-P is non-nil, retrieve/create node as a journal entry."
  (interactive "P")
  (let* ((region (and (use-region-p) (buffer-substring-no-properties (region-beginning) (region-end))))
         (citation (gnosis-nodes-pick-link journal-p (and arg (not region)))))
    (org-insert-link nil (car citation) (or region (cdr citation)))))

(defun gnosis-nodes--filetags ()
  "Return list of current filetags, or nil, ignoring narrowing."
  (org-with-wide-buffer
   (gnosis-org-get-filetags)))

(defun gnosis-nodes--write-filetags (tags)
  "Write TAGS in one FILETAGS keyword, preserving literal text and root ID."
  (org-with-wide-buffer
   (let ((keywords (gnosis-org--filetag-keywords))
         (line (format "#+filetags: :%s:" (mapconcat #'identity tags ":"))))
     (if keywords
         ;; Edit backwards so the parser's positions stay valid.  Remove only
         ;; keyword lines, not their affiliated keywords or trailing blanks.
         (dolist (keyword (reverse keywords))
           (goto-char (org-element-property :post-affiliated keyword))
           (delete-region (point) (line-end-position))
           (if (eq keyword (car keywords))
               (insert line)
             (when (eq (char-after) ?\n) (delete-char 1))))
       (goto-char (point-min))
       ;; Org owns file-level drawer placement, including leading comments.
       (when-let* ((drawer (org-get-property-block (point-min))))
         (goto-char (cdr drawer))
         (forward-line))
       ;; Insert before keywords or body: a #+ line may open an Org block.
       (unless (bolp) (insert "\n"))
       (insert line "\n")))))

(defun gnosis-nodes-insert-filetag (&optional tag)
  "Insert TAG as filetag.
At a heading, add TAG to heading tags.  Otherwise, add to #+FILETAGS."
  (interactive)
  (let ((tag (or tag (funcall gnosis-nodes-completing-read-func
                              "Select tag: " (gnosis-nodes--all-tags)))))
    (if (org-at-heading-p)
        (org-set-tags
         (cl-union (list tag) (org-get-tags nil t)
                   :test #'string=))
      (let ((existing (gnosis-nodes--filetags)))
        (unless (member tag existing)
          (gnosis-nodes--write-filetags (append existing (list tag))))))))

;;;###autoload
(defun gnosis-nodes-insert-tags (tags)
  "Insert TAGS as filetags."
  (interactive
   (list (completing-read-multiple
	  "Select tags (separated by ,): "
	  (gnosis-nodes--all-tags))))
  (let ((id (gnosis-org-get-id))
	(org-id-track-globally nil))
    (unless id (user-error "No enclosing node ID"))
    (org-with-wide-buffer
     (org-id-goto id)
     (if (org-current-level)
         (org-set-tags (cl-union tags (org-get-tags nil t) :test #'string=))
       (dolist (tag tags)
         (gnosis-nodes-insert-filetag tag))))))

;;;###autoload
(defun gnosis-nodes-visit-backlinks ()
  "Visit a note or card linking here."
  (interactive)
  (romacs-link-backlinks))

(defun gnosis-nodes-get-nodes-data (&optional node-ids)
  "Fetch node data for NODE-IDS or all nodes if not specified.
Returns a list of (ID TITLE BACKLINK-COUNT) for each node."
  (let* ((nodes (if node-ids
                    (gnosis-nodes-select '[id title] 'nodes
                                         `(in id ,(vconcat node-ids)))
                  (gnosis-nodes-select '[id title] 'nodes)))
         (backlinks (if node-ids
                        (gnosis-nodes-select '[dest source] 'node-links
                                             `(in dest ,(vconcat (mapcar #'romacs-link-node-key node-ids))))
                      (gnosis-nodes-select '[dest source] 'node-links)))
         (backlinks-count-hash (let ((hash (make-hash-table :test 'equal)))
                                 (dolist (link backlinks hash)
                                   (let ((dest (nth 0 link)))
                                     (puthash dest
                                              (1+ (or (gethash dest hash) 0))
                                              hash))))))
    (mapcar (lambda (node)
              (let ((id (nth 0 node))
                    (title (nth 1 node)))
                (list id title (or (gethash (romacs-link-node-key id) backlinks-count-hash) 0))))
            nodes)))

;;; Navigation

(defun gnosis-nodes-visit (id file)
  "Visit node or journal entry ID in FILE, widened, in `gnosis-nodes-mode'."
  (let ((org-id-track-globally nil))
    (unless (gnosis-nodes--journal-indexed-file-p file)
      (gnosis-nodes--check-node-ownership file))
    (find-file file)
    (widen)
    (goto-char (or (org-find-entry-with-id id)
                   (user-error "No ID %s in %s" id file)))
    (org-fold-show-context)
    (when-let* (((org-before-first-heading-p))
                (title (romacs-link-note-title-position)))
      (goto-char title))
    (gnosis-nodes-mode 1)))

(defun gnosis-nodes-goto-id (&optional id)
  "Visit file for ID.
Enable `gnosis-nodes-mode' and widen a resolved node or journal destination.
If file or id are not found, use `org-open-at-point' without changing modes.
Refuse unresolved basename ownership before visiting another file."
  (interactive)
  (if-let* ((file (and id (or (gnosis-nodes-path id)
                              (and (featurep 'gnosis-journal) (gnosis-journal-live-id-file id))))))
      (gnosis-nodes-visit id file)
    (org-open-at-point)))

;;; Minor mode

(defvar-keymap gnosis-nodes-mode-map
  :doc "gnosis-nodes keymap"
  "C-c C-x B" #'gnosis-nodes-visit-backlinks
  "C-c C-q" #'gnosis-nodes-insert-tags)

(define-minor-mode gnosis-nodes-mode
  "Gnosis nodes mode."
  :lighter " gnosis-nodes"
  :keymap gnosis-nodes-mode-map
  :global nil
  :group 'gnosis-nodes
  (if gnosis-nodes-mode
      (add-hook 'after-save-hook #'gnosis-nodes-update-file nil t)
    (remove-hook 'after-save-hook #'gnosis-nodes-update-file t)))

(defun gnosis-nodes--find-file-h ()
  "Enable `gnosis-nodes-mode' for org files in gnosis directories.
Added to `org-mode-hook'."
  (when (and buffer-file-name
             (derived-mode-p 'org-mode)
             (or (file-in-directory-p
                  buffer-file-name gnosis-nodes-dir)
                 (gnosis-nodes--journal-buffer-p)))
    (gnosis-nodes-mode 1)))

(add-hook 'org-mode-hook #'gnosis-nodes--find-file-h)

(provide 'gnosis-nodes)
;;; gnosis-nodes.el ends here
