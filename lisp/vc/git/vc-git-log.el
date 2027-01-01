;;; vc-git-log.el --- Git backend of the log graph  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The backend of the log graph (vc-log-graph.el) and commit inspector
;; (vc-commit.el).  Split ancestry from the rest of each line as it
;; arrives.  Decode decorations, author and subject only for requested rows.

;;; Code:

(require 'vc-git)
(require 'vc-git-change-parse)

(defconst vc-git--log-format "%H%x00%P%x00%h%x00%D%x00%aN%x00%at%x00%s"
  "Full id and parents, then the fields for display, separated by NUL.")

(defconst vc-git--commit-info-format
  "%H%x00%h%x00%P%x00%D%x00%aN%x00%aE%x00%at%x00%cN%x00%ct%x00%s%x00%b%x00"
  "NUL-separated commit fields, then raw, numstat and shortstat lines.")

(defun vc-git--log-filter-args (scope)
  "Return git log filter flags for SCOPE's search and filter keys."
  (let* ((grep (plist-get scope :grep))
         (author (plist-get scope :author))
         (pickaxe (plist-get scope :pickaxe))
         (diff-re (plist-get scope :diff-regexp))
         (since (plist-get scope :since))
         (until (plist-get scope :until))
         (has-grep (and grep (not (string-empty-p grep))))
         (has-match (or has-grep author pickaxe diff-re)))
    (append
     (and has-grep '("--extended-regexp"))
     (and has-match (not (plist-get scope :case-sensitive)) '("--regexp-ignore-case"))
     (and has-grep (list (concat "--grep=" grep)))
     (and has-grep (plist-get scope :invert-grep) '("--invert-grep"))
     (and author (not (string-empty-p author)) (list (concat "--author=" author)))
     (and pickaxe (not (string-empty-p pickaxe)) (list "-S" pickaxe))
     (and diff-re (not (string-empty-p diff-re)) (list "-G" diff-re))
     (and since (not (string-empty-p since)) (list (concat "--since=" since)))
     (and until (not (string-empty-p until)) (list (concat "--until=" until)))
     (and (plist-get scope :no-merges) '("--no-merges")))))

(defun vc-git--log-args (scope)
  "List SCOPE as in `vc-log-graph-show'.  For a review, :branch and
:exclude-branch name local branches even when tags share their names."
  (let ((file (plist-get scope :file)) (all (plist-get scope :all)))
    (append (list "log" "--topo-order" "--no-patch" "--no-notes" "--no-color" "--no-show-signature" "--decorate=full"
                  (concat "--format=" vc-git--log-format))
            (vc-git--log-filter-args scope)
            (and file '("--follow"))
            (and all '("--all"))
            '("--end-of-options")
            (if-let* ((branch (plist-get scope :branch))) (list (concat "refs/heads/" branch))
              (or (plist-get scope :revisions) (and (not all) '("HEAD"))))
            (when-let* ((base (plist-get scope :exclude-branch))) (list (concat "^refs/heads/" base)))
            (mapcar (lambda (rev) (concat "^" rev)) (plist-get scope :exclude))
            '("--")
            (and file (list file)))))

(defun vc-git--log-entry (line)
  "Split LINE into (ID PARENTS . DISPLAY) for the log feed."
  (let* ((id-end (string-search "\0" line))
         (parents-end (string-search "\0" line (1+ id-end))))
    (cons (substring line 0 id-end)
          (cons (split-string (substring line (1+ id-end) parents-end) " " t)
                (substring line (1+ parents-end))))))

(defun vc-git-log-graph (root scope lines done)
  "Stream SCOPE's commits in ROOT in topological order.  Return a stopper.
LINES receives batches of (ID PARENTS . DISPLAY) from `vc-git--log-entry'.
DONE receives nil when complete or the error."
  ;; make-process records the byte limit at creation. Even short Git
  ;; records thus yield after about 80 commits, including on wide histories.
  (let ((rest "") (read-process-output-max (min read-process-output-max 8192)))
    (vc-git--async root (vc-git--log-args scope)
                   (lambda (_out error)
                     (unless (or error (string-empty-p rest))
                       (funcall lines (list (vc-git--log-entry rest))))
                     (funcall done error))
                   :filter (lambda (_process text)
                             (let ((parts (split-string (concat rest text) "\n")))
                               (setq rest (car (last parts)))
                               (when (cdr parts)
                                 (funcall lines (mapcar #'vc-git--log-entry (nbutlast parts)))))))))

(defun vc-git--log-ref (text)
  "TEXT, one of git's full ref decorations, as (KIND . NAME): KIND
`current' (HEAD's branch), `head' (a detached HEAD), `branch', `remote',
`tag' or `other'."
  (cond ((string-prefix-p "HEAD -> " text)
         (cons 'current (string-remove-prefix "refs/heads/" (substring text 8))))
        ((equal text "HEAD") (cons 'head "HEAD"))
        ((string-prefix-p "tag: refs/tags/" text) (cons 'tag (substring text 15)))
        ((string-prefix-p "refs/heads/" text) (cons 'branch (substring text 11)))
        ((string-prefix-p "refs/remotes/" text) (cons 'remote (substring text 13)))
        (t (cons 'other (string-remove-prefix "refs/" text)))))

(defun vc-git-log-graph-parse (entry)
  "Decode ENTRY from `vc-git-log-graph' for a visible log row."
  (pcase-let ((`(,short ,refs ,author ,time . ,subject) (split-string (cddr entry) "\0")))
    (list :id (car entry) :parents (cadr entry) :short short
          :refs (mapcar #'vc-git--log-ref (split-string refs ", " t))
          :author author :time (string-to-number time)
          :subject (string-join subject "\0"))))

(defconst vc-git--commit-preview-limit 32
  "Maximum number of files returned automatically for a log selection.")

(defun vc-git--commit-lines (count)
  "Read COUNT lines here, leaving the rest in the process buffer."
  (let ((start (point)))
    (forward-line count)
    (split-string (buffer-substring-no-properties start (point)) "\n" t)))

(defun vc-git--commit-file (raw stat)
  "Combine one quoted RAW line with the matching numstat line STAT."
  (pcase-let ((`(,header ,path ,destination) (split-string raw "\t"))
              (`(,added ,deleted . ,_) (split-string stat "\t")))
    (append (vc-git--change-raw (split-string header " ") (vc-git--unquote path)
                               (and destination (vc-git--unquote destination)))
            (vc-git--change-stat added deleted))))

(defun vc-git--commit-preview ()
  "Read Git's shortstat and only the visible raw and numstat rows.
Without -z, Git quotes tabs and newlines in paths.  Each section has
one line per file, even for renames.  Jump by line index between them."
  (if (eobp) '(:file-count 0 :added 0 :deleted 0 :files nil)
    (let* ((case-fold-search nil)
           (total (save-excursion
                    (goto-char (point-max))
                    (forward-line -1)
                    (buffer-substring-no-properties (point) (pos-eol))))
           (count (string-to-number (string-trim-left total)))
           (plus (if (string-match "\\([0-9]+\\) insertion" total) (string-to-number (match-string 1 total)) 0))
           (minus (if (string-match "\\([0-9]+\\) deletion" total) (string-to-number (match-string 1 total)) 0))
           (size (min vc-git--commit-preview-limit count))
           (raw (vc-git--commit-lines size)))
      (forward-line (- count size))
      (let* ((files (cl-mapcar #'vc-git--commit-file raw (vc-git--commit-lines size)))
             ;; Shortstat counts binary and mode-only changes alike.  A
             ;; literal zero pair anywhere rules out an all-binary change.
             (binary (and files (= plus minus 0) (seq-every-p (lambda (f) (plist-get f :binary)) files)
                          (or (= count size) (not (search-forward "0\t0\t" nil t))))))
        (list :file-count count :added plus :deleted minus :binary binary :files files)))))

(defun vc-git--commit-info-parse ()
  "Read the commit fields and bounded file preview from Git's buffer."
  (goto-char (point-min))
  (when (search-forward "\0" nil t 11)
    (pcase-let ((`(,id ,short ,parents ,refs ,author ,email ,time ,committer ,ctime ,subject ,body . ,_)
                 (split-string (buffer-substring-no-properties (point-min) (point)) "\0")))
      (skip-chars-forward "\n")
      (cl-list* :id id
                :short short
                :parents (split-string (or parents "") " " t)
                :refs (mapcar #'vc-git--log-ref (split-string (or refs "") ", " t))
                :author (or author "")
                :email (or email "")
                :time (and time (not (string-empty-p time)) (string-to-number time))
                :committer (or committer "")
                :commit-time (and ctime (not (string-empty-p ctime)) (string-to-number ctime))
                :subject (or subject "")
                :body (string-trim-right (or body ""))
                (vc-git--commit-preview)))))

(defun vc-git-commit-info (root id callback)
  "Start reading structured metadata, message and diffstat for commit ID in ROOT.
Return a stopper.  CALLBACK receives (INFO ERROR), both nil if ID
names a tree or blob.  Annotated tags yield their commit's metadata."
  (vc-git--async root (list "-c" "log.showRoot=true" "log" "--no-walk" "-1"
                            "--no-color" "--no-show-signature" "--no-ext-diff"
                            "-M" "--raw" "--numstat" "--shortstat" "--diff-merges=first-parent" "--decorate=full"
                            (concat "--format=" vc-git--commit-info-format)
                            "--end-of-options" id "--")
                 (lambda (out error)
                   (funcall callback (and out (with-current-buffer out (vc-git--commit-info-parse))) error))
                 :environment (cons "LC_ALL=C" vc-git--query-environment)))

(defun vc-git-log-upstream (root callback)
  "Start resolving HEAD's upstream tracking ref in ROOT; return a stopper.
CALLBACK receives (REF ERROR), REF the upstream's short ref name."
  (vc-git--async root '("rev-parse" "--abbrev-ref" "--symbolic-full-name" "@{u}")
                 (vc-git--change-output callback #'string-trim)))

(provide 'vc-git-log)
;;; vc-git-log.el ends here
