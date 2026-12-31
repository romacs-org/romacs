;;; romacs-link.el --- Links shared by notes, cards and Markdown  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Org, Markdown and cards share link types.  Each type can define how
;; to open a link, get its title, check it and extract its target.
;; Gnosis stores the resulting destination keys in its index.

;;; Code:

(require 'subr-x)
(autoload 'gnosis-card-target "gnosis-card")
(autoload 'romacs-mail-link-target "romacs-mail-link")
(autoload 'gnosis-card-open "gnosis-card")
(autoload 'gnosis-card-check "gnosis-card")
(autoload 'gnosis-card-title "gnosis-card")
(autoload 'romacs-agent-link-open "romacs-agent-session")
(autoload 'romacs-agent-link-title "romacs-agent-index-window")
(autoload 'romacs-agent-link-check "romacs-agent-index-window")
(autoload 'romacs-agent-research-follow "romacs-agent-research-view")
(autoload 'romacs-mail-link-open "romacs-mail-link")
(autoload 'gnosis-lecture-open "gnosis-lecture")
(autoload 'gnosis-model-follow "gnosis-model-explore")
(autoload 'gnosis-link-title "gnosis-links")
(autoload 'gnosis-link-check "gnosis-links")
(autoload 'gnosis-nodes-pick-link "gnosis-nodes")
(autoload 'gnosis-nodes-find-links "gnosis-nodes-links")
(autoload 'gnosis-nodes-create-link "gnosis-nodes")
(autoload 'romacs-agent-index-find-links "romacs-agent-index-window")
(autoload 'library-ui-pick-find-links "library-ui-links")
(autoload 'library-ui-pick "library-ui-pick")
(autoload 'gnosis-nodes-visit "gnosis-nodes")
(autoload 'library-link-parts "library-query")
(autoload 'library-link-id "library-query")
(autoload 'library-follow "library")
(autoload 'library-link-title "library")
(autoload 'library-link-check "library")
(autoload 'org-id-open "org-id")
(autoload 'url-unhex-string "url-util")
(declare-function gnosis-lecture-here "gnosis-lecture" ())
(declare-function documents-citation "documents" (&optional page cached))
(declare-function org-entry-get "org" (pom property &optional inherit literal-nil))
(declare-function org-before-first-heading-p "org" ())
(declare-function org-get-heading "org" (&optional no-tags no-todo no-priority no-comment))
(defvar gnosis-db)
(defvar gnosis-dir)
(declare-function gnosis-journal-live-id-file "gnosis-journal" (id))
(declare-function gnosis-nodes-path "gnosis-nodes-index" (id))
(declare-function org-link-get-parameter "ol" (type key))
(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function org-mark-ring-push "org" (&optional pos buffer))
(declare-function org-export-data "ox" (data info))

(defvar romacs-link-types
  '(("id" :find gnosis-nodes-find-links :group "Notes" :limit 3 :create gnosis-nodes-create-link
     :pick gnosis-nodes-pick-link :here romacs-link--note :open romacs-link-open-id :title gnosis-link-title :check gnosis-link-check)
    ("agent" :find romacs-agent-index-find-links :group "Sessions" :limit 2
     :here romacs-agent-link-here :open romacs-agent-link-open :title romacs-agent-link-title :check romacs-agent-link-check)
    ("library" :find library-ui-pick-find-links :group "Library" :limit 3
     :pick library-ui-pick :here library-link-here :open library-follow :title library-link-title :check library-link-check
     :target library-link-id)
    ("gnosis-lecture" :here romacs-link--document :open gnosis-lecture-open :title romacs-link-lecture-title
     :target romacs-link-lecture-file)
    ("gnosis-model" :here gnosis-model-link-here :open gnosis-model-follow :title romacs-link-model-resource
     :target romacs-link-model-resource)
    ("research" :here romacs-agent-research-link-here :open romacs-agent-research-follow)
    ("mail" :here romacs-mail-link-here :open romacs-mail-link-open :target romacs-mail-link-target)
    ("card" :here gnosis-card-link-here :open gnosis-card-open :target gnosis-card-target :title gnosis-card-title :check gnosis-card-check))
  "Link operations by scheme.  A missing checker means unknown.
A :pick function reads and returns (LINK . TITLE) or signals quit.
In group order :find takes words, :limit and a cache private to one read.
At idle each finder gets nil words and zero limit to warm its cache.
A finder returns :rows of (LINK TITLE NOTE ICON [ALIAS]) up to the limit.
:accept takes LINK and returns its current pair or nil.  Optional :next returns
a longer page with the same prefix when idle.  :more opens the full picker.
A true :create enables the type’s :create function taking a new title.")

(defun romacs-link-title-table (rows title)
  "Index ROWS by folded TITLE once, retaining source order and duplicate names."
  (let ((by-name (make-hash-table :test #'equal)) names)
    (dolist (row (reverse rows))
      (when-let* ((name (funcall title row)) (key (romacs-search-fold name)))
        (push key names)
        (push row (gethash key by-name))))
    (cons names by-name)))

(defun romacs-link-title-matches (table words limit)
  "Find LIMIT rows for literal WORDS in TABLE, exact titles first.
Rank native matches by title prefix, word prefix, then substring.  Only
the first LIMIT of each rank can contribute, including repeated titles."
  (let* ((key (romacs-search-fold words)) (index (cdr table))
         (completion-ignore-case nil)
         (rows (reverse (take limit (gethash key index))))
         (hits (and (< (length rows) limit) (not (string-empty-p key))
                    (let ((completion-regexp-list (mapcar #'regexp-quote (split-string key))))
                      (all-completions "" (car table)))))
         (seen (make-hash-table :test #'equal)))
    (puthash key t seen)
    (when hits
      (dolist (rank '(prefix word other))
        (when (< (length rows) limit)
          (let* ((completion-regexp-list (and (eq rank 'word) (list (concat "[ :]" (regexp-quote key)))))
                 (names (pcase rank
                          ('prefix (all-completions key hits))
                          ('word (all-completions "" hits))
                          (_ hits)))
                 (counts (make-hash-table :test #'equal)))
            (dolist (name (take limit names))
              (unless (gethash name seen)
                (push (nth (gethash name counts 0) (gethash name index)) rows)
                (cl-incf (gethash name counts 0))))
            (maphash (lambda (name _) (puthash name t seen)) counts)))))
    (take limit (nreverse rows))))

(defconst romacs-link-prefixes
  '("id" "library" "gnosis-lecture" "gnosis-model" "research" "agent" "mail" "card")
  "Permanent storage namespaces, independent of installed handlers.")

(defun romacs-link-split (link)
  "Split LINK at its first colon into (TYPE . PATH), or return nil."
  (when-let* ((i (string-search ":" link)))
    (cons (downcase (substring link 0 i)) (substring link (1+ i)))))

(defun romacs-link-path (type value)
  "Return the path if VALUE is a TYPE link, nil for a bare argument."
  (when-let* ((parts (and (stringp value) (romacs-link-split value))))
    (and (equal (car parts) type) (cdr parts))))

(defun romacs-link-operation (type operation)
  "Return TYPE's function for OPERATION, if any."
  (plist-get (cdr (assoc type romacs-link-types)) operation))

(defun romacs-link-key (type target)
  "Encode TYPE and place-free TARGET as a destination key."
  (if (and (equal type "id")
           (not (member (car (romacs-link-split target)) romacs-link-prefixes)))
      target
    (concat type ":" target)))

(defun romacs-link-decode (key)
  "Return the (TYPE . TARGET) encoded by KEY."
  (let ((parts (romacs-link-split key)))
    (if (member (car parts) romacs-link-prefixes) parts (cons "id" key))))

(defun romacs-link-node-key (id)
  "Return the destination key for node ID."
  (romacs-link-key "id" id))

(defun romacs-link-node-id (key)
  "Return the node ID in KEY, or nil for another kind of link."
  (when (stringp key)
    (pcase (romacs-link-decode key)
      (`("id" . ,id) (and (equal key (romacs-link-node-key id)) id)))))

(defun romacs-link-destination (link)
  "Return the index key for authored LINK, or nil for an invalid link."
  (when-let* ((parts (romacs-link-split link))
              (type (car parts))
              (path (cdr parts))
              ((not (string-blank-p path)))
              ((member type romacs-link-prefixes))
              ((romacs-link-operation type :open))
              (target (funcall (or (romacs-link-operation type :target) #'identity) path)))
    (romacs-link-key type target)))

(declare-function library-item "library-store" (id-or-path))

(defun romacs-link-library-keys (id &optional file)
  "Index keys naming Library ID and its document FILE, if any."
  (let ((catalog (and (featurep 'library) (plist-get (library-item id) :path))) keys)
    (dolist (path (list file catalog))
      (when (and path (file-name-absolute-p path) (not (directory-name-p path)))
        (push (romacs-link-key "gnosis-lecture" (expand-file-name path)) keys)))
    (cons (romacs-link-key "library" id) (delete-dups keys))))

(defun romacs-link-lecture (path)
  "Decode lecture PATH into (FILE PAGE), or nil for an invalid citation."
  (when (string-match "\\`\\([0-9]+\\):\\(.+\\)\\'" path)
    (let ((page (string-to-number (match-string 1 path)))
          (file (decode-coding-string (url-unhex-string (match-string 2 path)) 'utf-8)))
      (when (and (file-name-absolute-p file) (not (file-remote-p file)))
        (list (expand-file-name file) (and (> page 0) page))))))

(defun romacs-link-lecture-file (path)
  "Return the local file of lecture PATH."
  (car (romacs-link-lecture path)))

(defun romacs-link-lecture-title (path)
  "Name lecture PATH without reading the document."
  (when-let* ((file (romacs-link-lecture-file path))) (file-name-nondirectory file)))

(defun romacs-link-model (path)
  "Split model PATH into (RESOURCE . HIGHLIGHT)."
  (when (string-match "\\`\\([^#?]+\\)\\(?:[#]\\(.+\\)\\|\\?target=\\([^&]+\\)\\(?:&.*\\)?\\)?\\'" path)
    (cons (match-string 1 path) (or (match-string 2 path) (match-string 3 path)))))

(defun romacs-link-model-resource (path)
  "Return the managed resource in model PATH."
  (car (romacs-link-model path)))

(defun romacs-link-note-title-position ()
  "Return the start of the title text before the first heading."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search t)
          (end (save-excursion (outline-next-heading) (point))))
      (catch 'title
        (while (re-search-forward "^[ \t]*#\\+title:[ \t]*" end t)
          (when (eq (org-element-type (org-element-at-point)) 'keyword)
            (throw 'title (point))))))))

(defun romacs-link--note ()
  "Cite the current heading or file itself, never a parent's ID."
  (when (and (derived-mode-p 'org-mode) (not (bound-and-true-p gnosis-card--citation)))
    (save-excursion
      (save-restriction
        (widen)
        (when-let* ((id (org-entry-get nil "ID")))
          (cons (concat "id:" id)
                (if (org-before-first-heading-p)
                    (when-let* ((start (romacs-link-note-title-position)))
                      (goto-char start)
                      (buffer-substring-no-properties start (pos-eol)))
                  (org-get-heading t t t t))))))))

(defun romacs-link--document ()
  "Use the reader's citation outside the Library."
  (or (and (featurep 'gnosis-lecture) (gnosis-lecture-here))
      (when (and buffer-file-name (derived-mode-p 'documents-mode))
        (documents-citation nil t))))

(defvar romacs-link-observing nil "Non-nil while querying a view without acting on it.")

(defun romacs-link-here (&optional explain)
  "Return (LINK . TITLE) at point, or nil.  Only ask loaded views.
With EXPLAIN, let the view explain an unavailable selection."
  (let ((romacs-link-observing (not explain)))
    (save-match-data
      (seq-some (lambda (entry)
                  (let ((here (plist-get (cdr entry) :here)))
                    (when (and here (fboundp here))
                      (if explain (funcall here) (ignore-error user-error (funcall here))))))
                romacs-link-types))))

(defun romacs-link-note-file (id)
  "Return the indexed file of ID if Gnosis is available."
  (and (require 'gnosis-nodes-index nil t)
       (or gnosis-db (file-exists-p (expand-file-name "gnosis.db" gnosis-dir)))
       (ignore-errors (gnosis-nodes-path id))))

(defun romacs-link-open-id (id &optional arg)
  "Open ID in Gnosis when indexed, otherwise pass it and ARG to Org."
  (when (string-empty-p id) (user-error "Empty id link"))
  (if-let* ((file (or (romacs-link-note-file id)
                      (and (featurep 'gnosis-journal) (gnosis-journal-live-id-file id)))))
      (progn (org-mark-ring-push) (gnosis-nodes-visit id file))
    (org-id-open id arg)))

(defun romacs-link--register-picker (type)
  "Install TYPE's string completion and remember it to recognize overrides."
  (when-let* ((pick (romacs-link-operation type :pick))
              ((if (and (equal type "id") (featurep 'org-id))
                   (eq (org-link-get-parameter type :complete) 'org-id-complete)
                 (not (org-link-get-parameter type :complete))))
              (complete (lambda (&optional _arg) (car (funcall pick)))))
    (org-link-set-parameters type :complete complete :romacs-picker complete)))

(with-eval-after-load 'org-id
  (org-link-set-parameters "id" :follow #'romacs-link-open-id)
  (romacs-link--register-picker "id"))

(defun romacs-link--org ()
  "Install built-in protocols in Org, except IDs registered separately."
  (dolist (entry romacs-link-types)
    (let ((type (car entry)) (open (plist-get (cdr entry) :open))
          (title (plist-get (cdr entry) :title)))
      (romacs-link--register-picker type)
      (when (and open (not (equal type "id")))
        (org-link-set-parameters
         type :follow (lambda (path &optional _) (funcall open path))
         :insert-description (lambda (link default)
                               (or (org-string-nw-p default)
                                   (and title (funcall title (cdr (romacs-link-split link))))))
         :export (lambda (path description _backend info)
                   (or (org-string-nw-p description)
                       (when-let* (title (text (funcall title path))) (org-export-data text info)))))))))

;;;###autoload (with-eval-after-load 'ol (require 'romacs-link))
(with-eval-after-load 'ol (romacs-link--org))

(provide 'romacs-link)
;;; romacs-link.el ends here
