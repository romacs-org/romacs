;;; vc-status-render.el --- Pure rendering of VC status buffers  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure formatting of a repository's status buffer (`vc-status.el'):
;; the persistent header line, the aligned Magit-style
;; header block with ref tags, section headings with diffstat totals,
;; log-style commit and stash rows, and worktree rows.  Faces inherit
;; theme faces and icons flow through `romacs-icon' on the `vc' surface;
;; the rule under the header is lisp/ui/romacs-ui.el's, the refs' tags and
;; their fitting are vc-ref-tag.el's.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-quantity)
(require 'romacs-truncate)
(require 'romacs-ui)
(require 'vc-change)
(require 'vc-commit-message)
(require 'vc-icon)
(require 'vc-ref-tag)

(defgroup vc-status nil
  "A repository's status: what to stage and commit."
  :group 'vc
  :prefix "vc-status-")

;;;; Faces

(defface vc-status-label '((t :inherit romacs-ui-kv-label))
  "A header block label such as Head, Upstream, Tag or Worktree.")

(defface vc-status-banner '((t :inherit (bold warning)))
  "The operation in progress, under the header block.")

(defface vc-status-clean '((t :inherit romacs-ui-success))
  "The indicator that the working tree has no uncommitted changes.")

(defface vc-status-ahead '((t :inherit romacs-ui-success))
  "Commits ahead of upstream or trunk.")

(defface vc-status-behind '((t :inherit romacs-ui-warning))
  "Commits behind upstream or trunk.")

(defface vc-status-stash '((t :inherit font-lock-type-face))
  "A stash reference name such as stash@{0}.")

(defface vc-status-worktree-path '((t :inherit romacs-icons-cyan :weight semi-bold))
  "A worktree directory name in a status buffer.")

(defface vc-status-worktree-owner '((t :inherit font-lock-variable-name-face))
  "An agent owning a worktree in a status buffer.")

(defface vc-status-worktree-dirty '((t :inherit vc-edited-state))
  "The mark of a worktree with modified tracked files.")

(defface vc-status-worktree-untracked '((t :inherit vc-locally-added-state))
  "The mark of a worktree whose only uncommitted files are untracked.")

(defface vc-status-worktree-settled '((t :inherit romacs-ui-muted))
  "A settled worktree row.")

;;;; Helpers

(defconst vc-status-render--label-width 10
  "Column width of header block labels.")

(defun vc-status-render--truncate (text width)
  "Truncate TEXT to at most WIDTH display columns with a 1-cell ellipsis."
  (if (<= width 0) ""
    (let ((truncate-string-ellipsis "…"))
      (romacs-truncate text width))))

(defun vc-status-render--pad (text width &optional align)
  "Fit TEXT into WIDTH display columns, ALIGN `left' (default) or `right'."
  (let* ((cut (vc-status-render--truncate text width))
         (gap (make-string (max 0 (- width (string-width cut))) ?\s)))
    (if (eq align 'right) (concat gap cut) (concat cut gap))))

(defun vc-status-render--tags (refs subject room &optional exclude)
  "REFS, each (KIND . NAME), as tags beside SUBJECT in ROOM columns, without
a remote's HEAD and the refs in EXCLUDE.  A name alone does not say which
ref it is: a branch and a tag may share it."
  (vc-ref-tag-fit
   (seq-remove (lambda (ref) (or (and (eq (car ref) 'remote) (string-suffix-p "/HEAD" (cdr ref)))
                                 (member ref exclude)))
               refs)
   (max 0 (- room (min (string-width subject) 24)))))

(defun vc-status-render--age (time now)
  "The cell that ends a row: how long before NOW its TIME was, or \"\".
It ends at the window's edge, not after a count of columns: a subject in
another script may be drawn wider than its columns."
  (let ((age (romacs-age time now)))
    (if (string-empty-p age) ""
      (concat (propertize (make-string (max 2 (- 6 (string-width age))) ?\s)
                          'display `(space :align-to (- right ,(string-width age))))
              (propertize age 'face 'vc-change-time)))))

(defun vc-status-render--marked-count (count role mark face)
  "COUNT after ROLE's icon, or MARK where it has none, in FACE; nil for none."
  (when (and (numberp count) (> count 0))
    (concat (vc-icon-mark role mark face) (propertize (number-to-string count) 'face face))))

(defun vc-status-render--ab (ahead behind)
  "Format AHEAD and BEHIND counts as colored badges, or empty string."
  (string-join (delq nil (list (vc-status-render--marked-count ahead 'vc-ahead "+" 'vc-status-ahead)
                               (vc-status-render--marked-count behind 'vc-behind "-" 'vc-status-behind)))
               " "))

(defun vc-status-render--label (name)
  "Format header label NAME padded to `vc-status-render--label-width'."
  (propertize (vc-status-render--pad name vc-status-render--label-width) 'face 'vc-status-label))

(defun vc-status-render--escape-ml (text)
  "Escape percent signs in TEXT for `header-line-format', before it has
faces: what is replaced loses them."
  (string-replace "%" "%%" text))

;;;; Persistent header line

(defun vc-status-render-tree-summary-data (data)
  "Return counts for DATA and whether any file can be staged.
Return nil when DATA is nil."
  (when data
    (let* ((files (plist-get data :files))
           (seen (make-hash-table :test #'equal))
           (conflicts 0)
           (added 0)
           (deleted 0) stageable)
      (dolist (f files)
        (puthash (plist-get f :file) t seen)
        (pcase (plist-get f :section)
          ('conflict (setq conflicts (1+ conflicts) stageable t))
          ((or 'untracked 'unstaged) (setq stageable t)))
        (when-let* ((a (plist-get f :added)))
          (setq added (+ added a)))
        (when-let* ((d (plist-get f :deleted)))
          (setq deleted (+ deleted d))))
      (list :count (hash-table-count seen)
            :stageable stageable
            :conflicts conflicts
            :added added
            :deleted deleted))))

(defun vc-status-render--tree-parts (summary)
  "The header line's parts of a working tree's SUMMARY counts, each (NAME . TEXT)."
  (when summary
    (let ((count (plist-get summary :count)) (conflicts (plist-get summary :conflicts))
          (added (plist-get summary :added)) (deleted (plist-get summary :deleted)))
      (if (zerop count)
          `((lines . ,(concat (vc-icon-space 'check 'vc-status-clean) (propertize "clean" 'face 'vc-status-clean))))
        `((lines . ,(when (or (> added 0) (> deleted 0)) (vc-file-row-counts added deleted)))
          (files . ,(propertize (format "%d %s" count (if (= count 1) "file" "files")) 'face 'vc-status-label))
          (conflicts . ,(when (> conflicts 0)
                          (propertize (format "%d %s" conflicts (if (= conflicts 1) "conflict" "conflicts"))
                                      'face 'error))))))))

(defun vc-status-render--worktrees-summary (worktrees)
  "Return the compact worktree badge of WORKTREES for the header line."
  (let ((total (or (plist-get worktrees :total) 0))
        (agents (or (plist-get worktrees :agents) 0)))
    (when (> total 0)
      (string-join
       (delq nil
             (list (when (> agents 0)
                     (concat (vc-icon-space 'vc-agent 'vc-status-worktree-owner)
                             (propertize (format "%d %s" agents (if (= agents 1) "agent" "agents"))
                                         'face 'vc-status-worktree-owner)))
                   (propertize (format "%d %s" total (if (= total 1) "worktree" "worktrees"))
                               'face 'vc-status-label)))
       "  "))))

(defconst vc-status-render--header-yields
  '((menu files root worktrees lines) (visit files root worktrees lines)
    (visit files root worktrees) (each files root) (all files name) (all name))
  "Header forms, narrowest first.  Each names the keys to show (menu
alone, through Visit, each set in turn, or all), then the parts to omit.")

(defun vc-status-render--header-forms (branches parts keys)
  "Build the header from BRANCHES (short to full), PARTS and KEYS.
The branch grows into the space left by Visit before adding line counts."
  (let ((suffixes (or (ensure-list keys) '(nil))) line)
    (dolist (form vc-status-render--header-yields line)
      (let ((text (string-join (cl-loop for (name . part) in parts
                                        when (and part (not (memq name (cdr form))))
                                        collect part)
                               "  ")))
        (dolist (branch (cond ((eq (car form) 'menu) '(nil))
                              ((memq 'lines form) (cons nil branches))
                              (t (last branches))))
          (dolist (suffix (pcase (car form)
                            ('menu (list (car suffixes)))
                            ('visit (list (or (cadr suffixes) (car suffixes))))
                            ('each (or (cdr suffixes) suffixes))
                            ('all (last suffixes))))
            (let ((next (concat " " (when branch (concat branch "  ")) text suffix)))
              (unless (equal next line)
                (when line (put-text-property 0 1 'romacs-header-narrower line next))
                (setq line next)))))))))

(defun vc-status-render-header-line (root data worktrees busy-p &optional tree-summary keys)
  "Render the status buffer's persistent header line, KEYS its end.
KEYS is a string or a list of suffixes, shortest first.  A narrowing pane
drops the file count, shortens the path to its folder, then drops Stage,
worktrees, changed lines and the branch before Visit.  Keep folder and menu.
ROOT is the repository root, DATA the status plist, WORKTREES the
worktree summary plist, and BUSY-P non-nil while reading.
When TREE-SUMMARY is non-nil, reuse that precomputed summary instead of
scanning DATA's files."
  (let* ((branch (plist-get data :branch))
         (ab (vc-status-render--ab (plist-get data :ahead) (plist-get data :behind)))
         (path (abbreviate-file-name (directory-file-name (or root "")))) (folder (file-name-nondirectory path))
         (root (lambda (text) (concat (vc-icon-space 'worktree 'romacs-icons-cyan)
                                      (propertize (vc-status-render--escape-ml text) 'face 'vc-status-worktree-path)))))
    (vc-status-render--header-forms
     (cl-loop for name in (if branch (vc-ref-tag-header-names branch) '(nil))
              collect (when data
                        (concat (if name (vc-ref-tag-words 'current (vc-status-render--escape-ml name))
                                  (vc-ref-tag-words 'head "detached"))
                                (unless (string-empty-p ab) (concat " " ab)))))
     `(,@(vc-status-render--tree-parts (or tree-summary (vc-status-render-tree-summary-data data)))
       (worktrees . ,(vc-status-render--worktrees-summary worktrees))
       (root . ,(funcall root path))
       (name . ,(funcall root (if (string-empty-p folder) path folder)))
       (busy . ,(when busy-p (propertize "..." 'face 'vc-status-label))))
     keys)))

;;;; Header block (Magit-style, zero key hints)

(defun vc-status-render--tag-visible-p (data)
  "Return non-nil when DATA's nearest tag should get its own header row."
  (when-let* ((tag (plist-get data :tag))
              (name (plist-get tag :name)))
    (not (and (zerop (or (plist-get tag :distance) 0))
              (seq-some (lambda (r) (and (eq (car r) 'tag) (equal (cdr r) name)))
                        (plist-get (plist-get data :head) :refs))))))

(defun vc-status-render--align (col)
  "Return a 1-space string displaying as whitespace aligned to column COL."
  (propertize " " 'display `(space :align-to ,col)))

(defun vc-status-render--head-tag (data)
  "What DATA's worktree has checked out, a branch or a lone commit, as a tag."
  (if-let* ((branch (plist-get data :branch))) (vc-ref-tag 'current branch)
    (vc-ref-tag 'head "detached")))

(defun vc-status-render--header-cols (data)
  "Compute shared (:tag :dist) column widths for header rows of DATA."
  (let* ((head-tag (vc-status-render--head-tag data))
         (up (plist-get data :upstream))
         (up-tag (and up (vc-ref-tag 'remote up)))
         (near-tag (and (vc-status-render--tag-visible-p data) (vc-status-render--nearest-tag data)))
         (linked (and (plist-get data :linked-main) (vc-ref-tag 'worktree "linked")))
         (ab (and up (vc-status-render--ab (plist-get data :ahead) (plist-get data :behind)))))
    (list :tag (+ 1 (apply #'max 0 (mapcar #'string-width (delq nil (list head-tag up-tag near-tag linked)))))
          :dist (if ab (string-width ab) 0))))

(defun vc-status-render--head-row (data cols now width)
  "Render the Head row of DATA aligned to COLS at NOW within WIDTH columns."
  (let* ((branch (plist-get data :branch))
         (oid (plist-get data :oid))
         (head (plist-get data :head))
         (upstream (plist-get data :upstream))
         (short (and oid (propertize (or (plist-get head :short) (vc-change-short oid)) 'face 'vc-change-id)))
         (age (vc-status-render--age (plist-get head :time) now))
         (subject (or (plist-get data :subject) ""))
         (dist-w (plist-get cols :dist))
         (hash-col (+ vc-status-render--label-width (plist-get cols :tag) (if (> dist-w 0) (+ 2 dist-w) 0) 2))
         (prefix (concat (vc-status-render--label "Head") (vc-status-render--head-tag data)
                         (vc-status-render--align hash-col)
                         (if short (concat short "  ") "")))
         (used (+ hash-col (if short (+ (string-width short) 2) 0)))
         (age-w (string-width age))
         (body-w (max 16 (- width used age-w)))
         ;; Not what the block's own rows name: an upstream may be a local branch.
         (tags-text (vc-status-render--tags
                     (plist-get head :refs) subject body-w
                     `((current . ,branch) (head . "HEAD") (remote . ,upstream) (branch . ,upstream))))
         (body (if oid
                   (vc-status-render--pad
                    (concat tags-text (vc-status-render--truncate subject (max 12 (- body-w (string-width tags-text)))))
                    body-w)
                 (propertize "no commit yet" 'face 'vc-status-label))))
    (concat prefix body age "\n")))

(defun vc-status-render--upstream-row (data cols width)
  "Render the Upstream row of DATA aligned to COLS within WIDTH columns, or nil."
  (when-let* ((upstream (plist-get data :upstream)))
    (let* ((ab (vc-status-render--ab (plist-get data :ahead) (plist-get data :behind)))
           (commit (plist-get data :upstream-commit))
           (short (and commit (propertize (or (plist-get commit :short)
                                              (vc-change-short (plist-get commit :id)))
                                          'face 'vc-change-id)))
           (dist-col (+ vc-status-render--label-width (plist-get cols :tag) 2))
           (dist-w (plist-get cols :dist))
           (hash-col (+ dist-col (if (> dist-w 0) (+ dist-w 2) 0)))
           (prefix (concat (vc-status-render--label "Upstream")
                           (vc-ref-tag 'remote upstream)
                           (unless (string-empty-p ab)
                             (concat (vc-status-render--align dist-col) ab))
                           (when short
                             (concat (vc-status-render--align hash-col) short "  "))))
           (used (+ hash-col (if short (+ (string-width short) 2) 0)))
           (subject (and commit (plist-get commit :subject))))
      (concat prefix
              (if subject (vc-status-render--truncate subject (max 16 (- width used))) "")
              "\n"))))

(defun vc-status-render--nearest-tag (data)
  "DATA's nearest tag as a tag, then its distance `+N' when HEAD is past it."
  (let* ((tag (plist-get data :tag))
         (distance (or (plist-get tag :distance) 0)))
    (concat (vc-ref-tag 'tag (plist-get tag :name))
            (if (> distance 0) (propertize (format " +%d" distance) 'face 'vc-change-time) ""))))

(defun vc-status-render--tag-row (data)
  "Render the Tag row of DATA when a reachable tag exists."
  (when (vc-status-render--tag-visible-p data)
    (concat (vc-status-render--label "Tag") (vc-status-render--nearest-tag data) "\n")))

(defun vc-status-render--linked-row (data cols owner)
  "Render the Worktree row of DATA read in a linked worktree, else nil."
  (when-let* ((main (plist-get data :linked-main)))
    (let* ((dist-w (plist-get cols :dist))
           (info-col (+ vc-status-render--label-width (plist-get cols :tag)
                        (if (> dist-w 0) (+ 2 dist-w) 0) 2)))
      (concat (vc-status-render--label "Worktree")
              (vc-ref-tag 'worktree "linked")
              (vc-status-render--align info-col)
              (when owner
                (concat (vc-icon-space 'vc-agent 'vc-status-worktree-owner)
                        (propertize owner 'face 'vc-status-worktree-owner) "  "))
              (propertize "→ " 'face 'vc-status-label)
              (propertize (abbreviate-file-name (directory-file-name main)) 'face 'vc-status-worktree-path)
              "\n"))))

(defun vc-status-render--bisect-state (state head)
  "Format bisect STATE against HEAD for the status banner."
  (let ((commit (lambda (c) (concat (propertize (vc-change-short (car c)) 'face 'vc-change-id) " " (cdr c))))
        (expected (plist-get state :expected)))
    (if-let* ((found (plist-get state :first-bad)))
        (concat (propertize "  first bad: " 'face 'shadow) (funcall commit found))
      (concat (propertize (format "  %d good · %d bad · %d skipped" (length (plist-get state :good))
                                  (if (plist-get state :bad) 1 0) (length (plist-get state :skip)))
                          'face 'shadow)
              (if head
                  (concat (propertize " · testing " 'face 'shadow) (propertize (vc-change-short head) 'face 'vc-change-id))
                "")
              (if (and head expected (not (equal head expected)))
                  (propertize (format " (bisect picked %s)" (vc-change-short expected)) 'face 'warning)
                "")))))

(defun vc-status-render--banner (operation &optional state)
  "Format an in-progress OPERATION banner with optional STATE, without hints."
  (concat (vc-icon-space 'warning 'vc-status-banner)
          (propertize (format "%s in progress" (capitalize (symbol-name operation))) 'face 'vc-status-banner)
          (or state "")
          "\n"))

(defun vc-status-render-header (data err slow waiting owner now width)
  "Render the status buffer's top header block without key hints.
DATA is the status plist, ERR any error string, SLOW and WAITING
describe a slow read, OWNER is any live agent in its worktree, NOW is
unix time and WIDTH is window width in columns."
  (let ((operation (plist-get data :operation))
        (bisect (plist-get data :bisect)))
    (concat
     (when slow
       (concat (vc-icon-space 'warning 'vc-status-banner)
               (propertize (format "Slow: still waiting on %s" (string-join waiting ", "))
                           'face 'vc-status-banner)
               "\n"))
     (cond (err (concat (propertize err 'face 'error) "\n"))
           ((null data) (concat (propertize "Reading the status..." 'face 'vc-status-label) "\n"))
           (t (let ((cols (vc-status-render--header-cols data)))
                (concat (vc-status-render--head-row data cols now width)
                        (or (vc-status-render--upstream-row data cols width) "")
                        (or (vc-status-render--tag-row data) "")
                        (or (vc-status-render--linked-row data cols owner) "")))))
     (and operation (not (eq operation 'bisect)) (vc-status-render--banner operation))
     (and bisect (vc-status-render--banner 'bisect (vc-status-render--bisect-state bisect (plist-get data :oid))))
     (when (and data (not err) (null (plist-get data :files)))
       (concat "\n" (vc-icon-space 'check 'vc-status-clean)
               (propertize "Working tree clean" 'face 'vc-status-clean) "\n"))
     (romacs-ui-rule) "\n")))

;;;; Section headings

(defun vc-status-render-heading (title icon count &optional extra)
  "A section heading with TITLE, ICON, COUNT and optional EXTRA text after
it, ruled to the edge: a function of whether the section is open, for
`romacs-sections-insert'."
  (let ((meta (and extra (not (string-empty-p extra)) extra)))
    (lambda (open)
      (romacs-ui-section-heading title :icon (vc-icon icon 'romacs-ui-section-heading) :count count :open open :meta meta :rule t))))

(defun vc-status-render-file-totals (files)
  "Return `+N −M' for FILES when any line counts are known, else nil."
  (let ((totals (vc-change--totals files)))
    (when (or (> (car totals) 0) (> (cdr totals) 0))
      (vc-file-row-counts (car totals) (cdr totals)))))

;;;; Commit and stash rows

(defun vc-status-render-commit (commit now width)
  "Render COMMIT, a rich commit plist, at NOW within WIDTH columns."
  (let* ((short (or (plist-get commit :short) (vc-change-short (or (plist-get commit :id) ""))))
         (author (or (plist-get commit :author) ""))
         (age (vc-status-render--age (plist-get commit :time) now))
         (subject (vc-commit-format-subject (or (plist-get commit :subject) "")))
         (show-author (and (>= width 68) (not (string-empty-p author))))
         (author-w (if show-author (min 15 (max 10 (/ width 7))) 0))
         (tail-w (+ (if show-author (+ 2 author-w) 0) (string-width age)))
         (id-w (max 7 (string-width short)))
         (body-w (max 16 (- width 2 id-w 2 tail-w)))
         (tags-text (vc-status-render--tags (plist-get commit :refs) subject body-w))
         (subj-w (max 8 (- body-w (string-width tags-text)))))
    (concat "  "
            (propertize (vc-status-render--pad short id-w) 'face 'vc-change-id)
            "  "
            (vc-status-render--pad (concat tags-text (vc-status-render--truncate subject subj-w)) body-w)
            (when show-author
              (concat "  " (propertize (vc-status-render--pad author author-w) 'face 'vc-change-author)))
            age)))

(defun vc-status-render-stash (stash now width)
  "Render STASH, a (:name :id :time :subject) plist, at NOW within WIDTH columns."
  (let* ((name (or (plist-get stash :name) ""))
         (age (vc-status-render--age (plist-get stash :time) now))
         (name-w (max 9 (string-width name)))
         (subj-w (max 16 (- width 2 name-w 2 (string-width age)))))
    (concat "  "
            (propertize (vc-status-render--pad name name-w) 'face 'vc-status-stash)
            "  "
            (vc-status-render--pad (or (plist-get stash :subject) "") subj-w)
            age)))

(defun vc-status-render-entry (kind entry now width)
  "Render ENTRY of section KIND, a stash or a commit, at NOW within WIDTH columns."
  (if (eq kind 'stashes) (vc-status-render-stash entry now width) (vc-status-render-commit entry now width)))

;;;; Worktree rows

(defun vc-status-render--wt-dirty (row)
  "Return the 1-cell dirty indicator of worktree ROW."
  (pcase (plist-get row :dirty)
    ('modified (propertize (or (vc-icon 'vc-modified 'vc-status-worktree-dirty)
                               (propertize "*" 'face 'vc-status-worktree-dirty))
                           'help-echo "Modified tracked files"))
    ('untracked (propertize "+" 'face 'vc-status-worktree-untracked 'help-echo "Untracked files"))
    ('unknown (propertize "?" 'face 'vc-change-time 'help-echo "Worktree state unknown"))
    (_ " ")))

(defun vc-status-render--wt-where (row &optional width)
  "What worktree ROW has checked out, its branch or a lone commit, as a tag
in at most WIDTH columns."
  (if-let* ((branch (plist-get row :branch))) (vc-ref-tag 'branch branch width)
    (let ((head (vc-change-short (or (plist-get row :head) ""))))
      (vc-ref-tag 'commit (if (string-empty-p head) "detached" head) width))))

(defun vc-status-render--wt-counts (row)
  "Return the ahead/behind badge of worktree ROW, or `≡' when even."
  (let ((ahead (plist-get row :ahead))
        (behind (plist-get row :behind)))
    (cond ((not (numberp ahead)) "")
          ((and (zerop ahead) (zerop (or behind 0)))
           (propertize "≡" 'face 'vc-change-time))
          (t (vc-status-render--ab ahead behind)))))

(defun vc-status-render--wt-progress (row)
  "Return the review progress badge of worktree ROW, or nil."
  (when-let* ((prog (plist-get row :progress)))
    (let ((face (if (= (car prog) (cdr prog)) 'vc-status-ahead 'vc-change-time)))
      (concat (vc-icon-space 'check face)
              (propertize (format "%d/%d" (car prog) (cdr prog)) 'face face)))))

(defun vc-status-render-worktrees-error (failure width)
  "Return a line within WIDTH columns saying the worktrees' listing met FAILURE."
  (propertize (vc-status-render--truncate (concat "  Listing failed: " (string-clean-whitespace failure)) width)
              'face 'error 'help-echo failure))

(defun vc-status-render-worktree-widths (rows width)
  "Compute aligned column widths (:name :branch :counts :owner) for ROWS in WIDTH."
  (let* ((has-owner (and (>= width 76) (seq-some (lambda (r) (plist-get r :owner)) rows)))
         (max-name (apply #'max 8 (mapcar (lambda (r)
                                            (string-width (file-name-nondirectory
                                                           (directory-file-name (or (plist-get r :path) "")))))
                                          rows)))
         (max-branch (apply #'max 8 (mapcar (lambda (r)
                                              (string-width (vc-status-render--wt-where r)))
                                            rows)))
         (max-counts (apply #'max 1 (mapcar (lambda (r) (string-width (vc-status-render--wt-counts r))) rows)))
         (name-w (min max-name (max 10 (/ width 6))))
         (branch-w (min max-branch (max 12 (/ width 4))))
         (owner-w (if has-owner (min 22 (max 12 (/ width 5))) 0)))
    (list :name name-w :branch branch-w :counts max-counts :owner owner-w)))

(defun vc-status-render-worktree (row now width &optional col-widths)
  "Render worktree ROW at NOW within WIDTH columns using COL-WIDTHS."
  (let* ((cols (or col-widths (vc-status-render-worktree-widths (list row) width)))
         (settled (plist-get row :settled))
         (owner (plist-get row :owner))
         (path (plist-get row :path))
         (name (file-name-nondirectory (directory-file-name (or path ""))))
         (icon (vc-icon-space 'worktree
                                             (if settled 'vc-status-worktree-settled 'vc-status-worktree-path)))
         (dirty (vc-status-render--wt-dirty row))
         (where (vc-status-render--pad (vc-status-render--wt-where row (plist-get cols :branch)) (plist-get cols :branch)))
         (counts (vc-status-render--pad (vc-status-render--wt-counts row) (plist-get cols :counts) 'right))
         (prog (vc-status-render--wt-progress row))
         (age (vc-status-render--age (plist-get row :time) now))
         (owner-w (if owner (plist-get cols :owner) 0))
         (owner-tag (when (> owner-w 0)
                      (let ((badge (concat (vc-icon-space 'vc-agent 'vc-status-worktree-owner)
                                           (propertize owner 'face 'vc-status-worktree-owner))))
                        (propertize (vc-status-render--pad badge owner-w)
                                    'help-echo (format "Agent: %s" owner)))))
         (left (concat "  " icon dirty " "
                       (propertize (vc-status-render--pad name (plist-get cols :name))
                                   'face (if settled 'vc-status-worktree-settled 'vc-status-worktree-path)
                                   'help-echo (abbreviate-file-name (or path "")))
                       "  " where "  " counts
                       (when prog (concat "  " prog))))
         (tail-w (+ (if owner-tag (+ 2 owner-w) 0) (string-width age)))
         (subj-w (max 12 (- width (string-width left) 2 tail-w)))
         (subject (propertize (vc-status-render--pad (or (plist-get row :subject) "") subj-w)
                              'face (if settled 'vc-status-worktree-settled 'default))))
    (concat left "  " subject
            (when owner-tag (concat "  " owner-tag))
            age)))

(provide 'vc-status-render)
;;; vc-status-render.el ends here
