;;; romacs-live-source.el --- Read and compare Live Update sources  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A survey compares files from Git or disk with the session's build
;; and live copies.  The worker only needs the request.  The main VM
;; reads the session (`romacs-live--session') and plans the changes against
;; it (romacs-live-plan.el) before applying any.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-build)
(require 'romacs-live-forms)
(require 'romacs-live-plan)
(require 'warm-restart-paths)

(declare-function romacs-runtime-epoch "crates/romacs-vm/src/prims/sysname.rs" ())
(declare-function cl-struct-slot-info "cl-macs" (struct-type))

(defvar romacs-live-ledger nil
  "What this session runs beyond its build: a plist, `:build' (the build's
`:commit', `:tree' and `:root') and `:entries', one plist a file: `:path'
\(lisp/... in a Romacs tree, else absolute), `:file' (its copy in the
content store), `:base' and `:new' (git blobs: what the session had, what
it has), `:source', `:time' and `:state' (`loaded', `staged' or
`partial').  A partial one, which did not load whole, has `:applied', the
store copy the session loaded before it, or nil for the build's own;
`:macros', whether its loads changed a macro or struct; `:made', the
literals they gave variables, an alist to (VALUE); and `:ended', whether
`:new' loaded to its end, its options and variables still to set.
`:owed' has the paths of the files that a changed macro or struct makes load
again and that have not since.  Nil with neither entries nor owed files.")

(defvar romacs-live--retired nil
  "Deleted live paths and their load-history filenames, for re-addition.
Local to this session.  No entry here is staged or replayed.")

;;;; The build and what the session loaded

(defun romacs-live--runtime-root ()
  "This session's runtime root: the directory holding its build.json, else
`ROMACS_RUNTIME_ROOT', else nil."
  (let ((candidates (delq nil (list (getenv "ROMACS_RUNTIME_ROOT") invocation-directory
                                    (and invocation-directory (expand-file-name ".." invocation-directory))))))
    (or (cl-find-if (lambda (dir) (file-exists-p (expand-file-name "build.json" dir))) candidates)
        (getenv "ROMACS_RUNTIME_ROOT"))))

(defun romacs-live-build ()
  "This session's build as a plist with `:commit', `:tree', `:root', `:epoch'
and `:executable' (`romacs-live--executable').  The commit is nil when the
runtime root has no build.json."
  (warm-restart-locally
    (let* ((root (romacs-live--runtime-root))
           (record (romacs-build-record root)))
      (list :commit (plist-get record :commit) :tree (plist-get record :tree) :root root
            :epoch (and (fboundp 'romacs-runtime-epoch) (romacs-runtime-epoch))
            :executable (romacs-live--executable)))))

(defun romacs-live--executable ()
  "The file this session's program is, as its number and time, or nil when
it cannot be told, as on Linux once it was replaced."
  (warm-restart-locally
    (when-let* ((file (file-attributes (file-truename (romacs-build-running-program)))))
      (list (file-attribute-file-identifier file) (file-attribute-modification-time file)))))

(defun romacs-live--lisp-roots (root)
  "The directory names under which ROOT's Lisp tree is loaded from."
  (delete-dups
   (cl-loop for dir in (delq nil (list (and root (expand-file-name "lisp" root))
                                       (and root (expand-file-name "share/romacs/lisp" root))
                                       (and (bound-and-true-p lisp-directory) lisp-directory)))
            when (file-directory-p dir)
            append (list (file-name-as-directory (expand-file-name dir))
                         (file-name-as-directory (file-truename dir))))))

(defun romacs-live--roots ()
  "The directory names this session's build has its Lisp tree under."
  (romacs-live--lisp-roots (plist-get (romacs-live-build) :root)))

(defun romacs-live--relative (file roots)
  "FILE as lisp/... when it is under one of ROOTS, else nil."
  (cl-loop for root in roots
           when (string-prefix-p root file) return (concat "lisp/" (substring file (length root)))))

(defun romacs-live--entry (path)
  "The ledger's entry for PATH, or nil."
  (romacs-live--entry-of path (plist-get romacs-live-ledger :entries)))

(defun romacs-live--whole-copy (entry)
  "The store copy of ledger ENTRY's file that last loaded whole or waits
for a `require'; nil when that is the build's own copy."
  (plist-get entry (if (eq (plist-get entry :state) 'partial) :applied :file)))

(defun romacs-live--set-ledger (entries owed)
  "Make the ledger ENTRIES and the paths OWED, on the build it has."
  (setq romacs-live-ledger
        (and (or entries owed)
             (list :build (or (plist-get romacs-live-ledger :build) (romacs-live-build)) :entries entries :owed owed))))

(defun romacs-live--set-owed (owed)
  "Make OWED the paths the ledger has as still to load again."
  (romacs-live--set-ledger (plist-get romacs-live-ledger :entries) owed))

(defun romacs-live--set-entry (entry)
  "Put ENTRY in the ledger in place of PATH's, or drop PATH's when ENTRY
has only `:path', with its directory first on `load-path' in place of the
old one's."
  (let* ((path (plist-get entry :path))
         (old (romacs-live--entry path))
         (others (cl-remove path (plist-get romacs-live-ledger :entries) :key (lambda (e) (plist-get e :path)) :test #'equal)))
    (when-let* ((dir (plist-get old :dir))
                ((not (equal dir (plist-get entry :dir))))
                ((not (cl-find dir others :key (lambda (e) (plist-get e :dir)) :test #'equal))))
      (setq load-path (delete dir load-path)))
    (when-let* ((dir (plist-get entry :dir)))
      (setq load-path (cons dir (delete dir load-path))))
    (romacs-live--set-ledger (if (plist-get entry :file) (append others (list entry)) others)
                             (plist-get romacs-live-ledger :owed))))

(defun romacs-live--loaded (roots)
  "A table of the files the session loaded, each path (lisp/... or
absolute) to the name load-history has it by: the build's copy, a store
copy of the ledger's, or a file by its own name."
  (let ((table (make-hash-table :test #'equal))
        (stored (make-hash-table :test #'equal)))
    (pcase-dolist (`(,path . ,file) romacs-live--retired) (puthash file path stored))
    (dolist (entry (plist-get romacs-live-ledger :entries))
      (dolist (file (delq nil (list (plist-get entry :applied) (plist-get entry :file))))
        (puthash (file-truename file) (plist-get entry :path) stored)))
    (dolist (entry (reverse load-history))
      (when-let* ((file (and (stringp (car entry)) (car entry))))
        (puthash (or (gethash file stored) (gethash (ignore-errors (file-truename file)) stored)
                     (romacs-live--relative file roots) file)
                 file table)))
    table))

(defun romacs-live--histories ()
  "A table of the files the session loaded, each path to its load-history entry."
  (let ((table (romacs-live--loaded (romacs-live--roots))) (entries (make-hash-table :test #'equal)))
    (dolist (entry load-history)
      (unless (gethash (car entry) entries) (puthash (car entry) entry entries)))
    (maphash (lambda (path file) (puthash path (gethash file entries) table)) table)
    table))

(defun romacs-live--request (source)
  (let ((build (or (plist-get romacs-live-ledger :build) (romacs-live-build))))
    (list :source source :build build
          ;; A partial entry's file loads again: it has no blob to compare.
          :ledger (mapcar (lambda (e) (list (plist-get e :path) (plist-get e :new) (romacs-live--whole-copy e)
                                            (eq (plist-get e :state) 'partial)))
                          (plist-get romacs-live-ledger :entries))
          :retired romacs-live--retired)))

;;;; Sources

(defun romacs-live--git (directory &rest args)
  "Git ARGS in DIRECTORY: its output as bytes; signal when it fails."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let* ((coding-system-for-read 'no-conversion)
           (default-directory (file-name-as-directory directory))
           (status (apply #'call-process "git" nil (list t nil) nil args)))
      (unless (eql status 0)
        (error "git %s failed in %s" (string-join args " ") directory))
      (buffer-string))))

(defun romacs-live--z (bytes)
  "BYTES, a NUL-separated git listing, as decoded strings."
  (mapcar (lambda (s) (decode-coding-string s 'utf-8)) (split-string bytes "\0" t)))

(defun romacs-live--blob (bytes)
  "The git blob id of BYTES, as `git hash-object' names them."
  (secure-hash 'sha1 (concat (string-to-unibyte (format "blob %d\0" (length bytes))) bytes)))

(defun romacs-live--read-file (file)
  "FILE's (BLOB . BYTES), read once, or nil when it is no regular file."
  (and (file-regular-p file)
       (let ((bytes (romacs-live--bytes file))) (cons (romacs-live--blob bytes) bytes))))

(defun romacs-live--bytes (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'no-conversion)) (insert-file-contents-literally file))
    (buffer-string)))

(defconst romacs-live--epoch-directory "etc/romacs-runtime-epoch.d")

(defun romacs-live--tree-p (directory)
  "Whether DIRECTORY holds a Romacs runtime generation."
  (or (file-directory-p (expand-file-name romacs-live--epoch-directory directory))
      (file-regular-p (expand-file-name "etc/romacs-runtime-epoch" directory))))

(defun romacs-live--tree-of (file)
  "The Romacs tree whose lisp/ contains FILE, or nil."
  (when-let* ((dir (locate-dominating-file file #'romacs-live--tree-p)))
    (and (string-prefix-p (expand-file-name "lisp/" dir) (expand-file-name file)) (expand-file-name dir))))

(defun romacs-live--epoch-digest (names)
  "The runtime generation recorded by fragment NAMES, or nil."
  (when names
    (secure-hash 'sha256 (mapconcat (lambda (name) (concat name "\0")) (sort names #'string<) ""))))

(defun romacs-live--tree-epoch (tree)
  "Read the fragment names from TREE and return their runtime generation."
  (let ((dir (expand-file-name romacs-live--epoch-directory tree)))
    (when (file-directory-p dir)
      (romacs-live--epoch-digest (directory-files dir nil directory-files-no-dot-files-regexp t)))))

(defun romacs-live--revision-epoch (repo sha)
  "Read the fragment names from SHA in REPO and return their generation."
  (let ((dir (concat romacs-live--epoch-directory "/")))
    (romacs-live--epoch-digest
     (mapcar (lambda (path) (substring path (length dir)))
             (romacs-live--z (romacs-live--git repo "ls-tree" "-rz" "--name-only" sha "--" dir))))))

(defun romacs-live--epoch-refusals (epochs expected)
  "Why the source EPOCHS cannot load in a build of generation EXPECTED."
  (cl-loop for epoch in (delete-dups epochs)
           unless (and expected (equal epoch expected))
           collect (format "The runtime epoch is %s and this executable was built for %s. It needs an install"
                           (or epoch "unavailable") (or expected "an unknown generation"))))

(defun romacs-live--short (rev) (substring rev 0 (min 9 (length rev))))

(defun romacs-live--candidates (source commit)
  "Candidates from SOURCE compared to COMMIT as (LABEL NAMES EPOCHS READ).
NAMES are changed paths.  EPOCHS are the source runtime generations.
READ returns (BLOB . BYTES) for a path, or nil if absent."
  (pcase (plist-get source :kind)
    ('rev
     (let* ((repo (plist-get source :repository))
            (sha (string-trim (romacs-live--git repo "rev-parse" "--verify" (concat (plist-get source :rev) "^{commit}")))))
       (list (format "%s@%s" (plist-get source :rev) (romacs-live--short sha))
             (romacs-live--z (romacs-live--git repo "diff" "--name-only" "-z" commit sha))
             (list (romacs-live--revision-epoch repo sha))
             (lambda (path)
               (let ((line (romacs-live--git repo "ls-tree" sha "--" path)))
                 (when (string-match "\\`[0-9]+ blob \\([0-9a-f]+\\)\t" line)
                   (let ((blob (match-string 1 line)))
                     (cons blob (romacs-live--git repo "cat-file" "blob" blob)))))))))
    ('worktree
     (let* ((tree (file-name-as-directory (expand-file-name (plist-get source :directory))))
            (head (string-trim (romacs-live--git tree "rev-parse" "HEAD")))
            (dirty (not (string-empty-p (romacs-live--git tree "status" "--porcelain" "--" "lisp")))))
       (list (format "%s@%s%s" (file-name-nondirectory (directory-file-name tree)) (romacs-live--short head)
                     (if dirty "+dirty" ""))
             (delete-dups (append (romacs-live--z (romacs-live--git tree "diff" "--name-only" "-z" commit))
                                  (romacs-live--z (romacs-live--git tree "ls-files" "-z" "--others" "--exclude-standard" "--" "lisp"))))
             (list (romacs-live--tree-epoch tree))
             (lambda (path) (romacs-live--read-file (expand-file-name path tree))))))))

(defun romacs-live--files-candidates (files)
  "Candidates from explicit FILES as (LABEL NAMES EPOCHS READ)."
  (let ((seen (make-hash-table :test #'equal)) names epochs)
    (dolist (file files)
      (let* ((file (expand-file-name file)) (tree (romacs-live--tree-of file))
             (key (if tree (file-relative-name file tree) file)))
        (when tree (push (romacs-live--tree-epoch tree) epochs))
        (unless (gethash key seen)
          (puthash key file seen)
          (push key names))))
    (setq names (nreverse names))
    (list (if (cdr names) (format "%d files" (length names)) (file-name-nondirectory (gethash (car names) seen)))
          names epochs
          (lambda (path) (romacs-live--read-file (gethash path seen))))))

(defun romacs-live--text (bytes)
  (and bytes (decode-coding-string bytes 'utf-8)))

;;;; The survey

(defun romacs-live--installed-file (path root)
  "Read PATH's build copy under Lisp ROOT, if it has one."
  (and root (string-prefix-p "lisp/" path)
       (romacs-live--read-file (expand-file-name (substring path 5) root))))

(defconst romacs-live--index-paths 100
  "More paths than this share one walk of the session's lists.
Fewer search them natively, which costs less than building the table.")

(defun romacs-live--session-index (paths ledger retired)
  "PATHS' records as `romacs-live--session-records' has them, from one
walk of each of LEDGER and RETIRED."
  (let ((index (make-hash-table :test #'equal :size (length paths))))
    (dolist (path paths) (puthash path (list nil nil) index))
    (dolist (entry ledger)
      (let ((slot (gethash (car-safe entry) index)))
        (when (and slot (not (car slot))) (setcar slot entry))))
    (dolist (entry retired)
      (let ((slot (gethash (car-safe entry) index)))
        (when (and slot (not (cdar slot)) (not (cadr slot))) (setcar (cdr slot) entry))))
    (mapcar (lambda (path) (gethash path index)) paths)))

(defun romacs-live--session-records (paths request)
  "Each of PATHS' (LEDGER RETIRED) in REQUEST's session, in order: its
first `:ledger' entry as `assoc' finds it, and its first `:retired' one
when that entry holds nothing."
  (let ((ledger (plist-get request :ledger)) (retired (plist-get request :retired)))
    (if (> (length paths) romacs-live--index-paths)
        (romacs-live--session-index paths ledger retired)
      (mapcar (lambda (path)
                (let ((stored (assoc path ledger)))
                  (list stored (and (not (cdr stored)) (assoc path retired)))))
              paths))))

(defun romacs-live--survey-file (path read root session)
  "Compare PATH from READ with its SESSION record and installed Lisp ROOT.
SESSION is PATH's (LEDGER RETIRED) from `romacs-live--session-records'.
A partial load is retried.  A retired file loads again if it returns,
even when its text matches the build."
  (let* ((installed (romacs-live--installed-file path root))
         (stored (cdr (nth 0 session)))
         (previous (and (not stored) (cdr (nth 1 session))))
         (base (or (car stored) (car installed)))
         (got (funcall read path)))
    (unless (if previous (null got)
              (and base (not (nth 2 stored)) (equal (car got) base)))
      (let* ((file (or previous (nth 1 stored)))
             (had (cond ((and file (romacs-live--read-file file)))
                        (previous (error "%s: retired copy missing. Run romacs-restart before reloading" path))
                        (t installed))))
        (list :path path :base (if (nth 2 stored) (car had) base) :new (car got) :build-blob (car installed)
              :bytes (cdr got) :text (romacs-live--text (cdr got)) :old (romacs-live--text (cdr had)))))))

(defun romacs-live--survey-paths (names epochs request explicit)
  "Classify NAMES and EPOCHS for REQUEST into (PATHS REFUSALS WARNINGS).
Unless the files are EXPLICIT, also check live and retired paths.
They may have returned to the build's contents, absent from the diff."
  (let* ((build (plist-get request :build))
         (refusals (romacs-live--epoch-refusals epochs (plist-get build :epoch)))
         (paths nil) (rust 0))
    (dolist (name names)
      (cond ((or (string-prefix-p "lisp/vm/" name) (equal name "lisp/bundled.json"))
             (push (format "%s is read by the VM itself: it needs an install" name) refusals))
            ((and (string-suffix-p ".el" name) (or explicit (string-prefix-p "lisp/" name)))
             (push name paths))
            ((string-prefix-p "crates/" name) (cl-incf rust))))
    (unless explicit
      (let ((seen (make-hash-table :test #'equal)))
        (dolist (path paths) (puthash path t seen))
        (dolist (entry (append (plist-get request :ledger) (plist-get request :retired)))
          (let ((path (car entry)))
            (when (and (string-prefix-p "lisp/" path) (not (gethash path seen)))
              (puthash path t seen)
              (push path paths))))))
    (list (sort paths #'string<) (nreverse refusals)
          (when (> rust 0)
            (list (format "%d Rust files differ from build %s: Lisp that needs them waits for an install"
                          rust (romacs-live--short (plist-get build :commit))))))))

(defun romacs-live-survey (request)
  "What REQUEST's source has that this session lacks, as data.
REQUEST is a plist: `:source' (`:kind' `rev' with `:repository' and
`:rev', `worktree' with `:directory', `files' with `:files'), `:build'
\(`romacs-live-build'), `:ledger' (an alist of path to (BLOB FILE PARTIAL),
FILE the copy that last loaded whole, nil for the build's),
and `:retired' (paths to previous filenames).  The value is a plist:
`:label', `:files' (one plist a path that differs: `:path', `:base',
`:new' and `:build-blob' blobs, `:bytes', `:old' text, `:text'),
`:refusals' and `:warnings' (strings)."
  (let* ((source (plist-get request :source))
         (explicit (eq (plist-get source :kind) 'files))
         (build (plist-get request :build))
         (commit (plist-get build :commit))
         (root (and commit (car (romacs-live--lisp-roots (plist-get build :root))))))
    (if (not (or commit explicit))
        (list :label nil :files nil
              :refusals (list (format "This session's build is unknown: no build.json in %s; name the files instead"
                                      (or (plist-get build :root) "its runtime root")))
              :warnings nil)
      (pcase-let* ((`(,label ,names ,epochs ,read)
                    (if explicit (romacs-live--files-candidates (plist-get source :files))
                      (romacs-live--candidates source commit)))
                   (`(,paths ,refusals ,warnings)
                    (romacs-live--survey-paths names epochs request explicit)))
        (list :label label
              :files (cl-loop for path in paths
                              for session in (romacs-live--session-records paths request)
                              for file = (romacs-live--survey-file path read root session)
                              when file collect file)
              :refusals refusals :warnings warnings)))))

(defun romacs-live--replay-survey (ledger)
  "A survey (`romacs-live-survey''s value) that puts LEDGER's files back
over this session's build, each from its store file while its base is
still the build's copy.  An entry the build now has is `landed', one
whose base the build no longer has `superseded', a partial one or one
whose store file is gone `dropped': each left out, and said."
  (let* ((build (romacs-live-build))
         (roots (romacs-live--lisp-roots (plist-get build :root)))
         (root (and (plist-get build :commit) (car roots)))
         (files nil) (dropped nil))
    (dolist (entry (plist-get ledger :entries))
      (let* ((path (plist-get entry :path))
             (installed (romacs-live--installed-file path root))
             (store (romacs-live--read-file (plist-get entry :file)))
             (origin (if (plist-member entry :origin) (plist-get entry :origin) (plist-get entry :base)))
             (why (cond ((equal (car installed) (plist-get entry :new)) 'landed)
                        ((not (equal (car installed) origin)) 'superseded)
                        ((eq (plist-get entry :state) 'partial) 'partial)
                        ((not (equal (car store) (plist-get entry :new))) 'lost))))
        (if why
            (push (list :path path :why why) dropped)
          (push (list :path path :base origin :new (plist-get entry :new)
                      :build-blob (car installed) :bytes (cdr store) :text (romacs-live--text (cdr store))
                      :old (romacs-live--text (cdr installed)) :source (plist-get entry :source))
                files))))
    (list :label "the ledger" :files (nreverse files) :refusals nil :warnings nil :dropped (nreverse dropped))))

;;;; The session, as the plan reads it

(defun romacs-live--definers (files)
  "The definers FILES' macros stand for, an alist (`romacs-live-forms-canonical'):
those the files declare, loaded or not, before those the session has."
  (append (cl-loop for file in files append (romacs-live-forms-declarations (plist-get file :forms)))
          (cl-loop for head in (delete-dups (cl-loop for file in files
                                                     append (mapcar #'car-safe (romacs-live-forms-canonical (plist-get file :forms)))
                                                     append (mapcar #'car-safe (romacs-live-forms-canonical (plist-get file :old-forms)))))
                   for definer = (and (symbolp head) (get head 'romacs-live-definer))
                   when definer collect (cons head definer))))

(define-error 'romacs-live-unreadable "Live update: a file does not read")

(defun romacs-live-forms-read (text &optional name)
  "The top-level forms of TEXT, Lisp source, in order.
Signal `romacs-live-unreadable' with NAME and the position when a form
does not read."
  (with-temp-buffer
    (set-syntax-table emacs-lisp-mode-syntax-table)
    (insert text)
    (goto-char (point-min))
    (let ((forms nil))
      (condition-case err
          (while (progn (forward-comment (buffer-size)) (not (eobp)))
            (push (read (current-buffer)) forms))
        (error (signal 'romacs-live-unreadable (list name (point) (error-message-string err)))))
      (nreverse forms))))

(defun romacs-live--names-its-file-p (text)
  "Whether TEXT, Lisp source, names the file that it is loaded from."
  (let ((case-fold-search nil))
    (with-syntax-table emacs-lisp-mode-syntax-table
      (string-match-p "\\_<load-\\(?:true-\\)?file-name\\_>" text))))

(defun romacs-live--parse (survey)
  "SURVEY with its files' texts read, `:text' as `:forms' and `:old', as far
as it reads, as `:old-forms'; `:names-its-file' says whether `:text' names the
file it loads from.  A file whose text does not read is a refusal."
  (let ((files nil) (refusals (plist-get survey :refusals)))
    (dolist (file (plist-get survey :files))
      (let ((path (plist-get file :path)) (text (or (plist-get file :text) "")))
        (condition-case err
            (push (append (list :forms (romacs-live-forms-read text path) :names-its-file (romacs-live--names-its-file-p text)
                                :old-forms (ignore-errors (romacs-live-forms-read (or (plist-get file :old) "") path)))
                          file)
                  files)
          (romacs-live-unreadable
           (push (format "%s does not read at %s: %s" (nth 1 err) (nth 2 err) (nth 3 err)) refusals)))))
    (let ((definers (romacs-live--definers files)))
      (append (list :files (mapcar (lambda (file)
                                     (append (list :forms (romacs-live-forms-canonical (plist-get file :forms) definers)
                                                   :old-forms (romacs-live-forms-canonical (plist-get file :old-forms) definers))
                                             file))
                                   (nreverse files))
                    :refusals refusals)
              survey))))

(defun romacs-live--layouts (files)
  "The slot names the session's structs have of those FILES' `:forms'
define, an alist by struct."
  (cl-loop for file in files
           append (cl-loop for ((kind name)) in (car (romacs-live-forms-definitions (plist-get file :forms)))
                           for slots = (and (eq kind 'struct) (get name 'cl--class) (fboundp 'cl-struct-slot-info)
                                            (ignore-errors (mapcar #'car (cdr (cl-struct-slot-info name)))))
                           when slots collect (cons name slots))))

(defun romacs-live--session (files)
  "What `romacs-live-plan' reads of this session for FILES, a survey's.
A plist: `:live', `:owed' and `:retired', the paths of the ledger's files,
of those it owes a load and of the deleted ones; `:partial', its partial
entries; `:loaded', the table of `romacs-live--histories'; `:files', by
path, a plist for each loaded file not deleted: `:path', `:exact' (the name
it was loaded by, nil when that file is gone), `:requires' and `:provides';
and `:layouts' (`romacs-live--layouts')."
  (let* ((loaded (romacs-live--histories))
         (retired (mapcar #'car romacs-live--retired))
         (entries (plist-get romacs-live-ledger :entries)))
    (list :live (mapcar (lambda (e) (plist-get e :path)) entries)
          :partial (cl-remove 'partial entries :key (lambda (e) (plist-get e :state)) :test-not #'eq)
          :owed (plist-get romacs-live-ledger :owed) :retired retired :loaded loaded
          :files (cl-loop for path in (sort (hash-table-keys loaded) #'string<)
                          for entry = (gethash path loaded)
                          unless (member path retired)
                          collect (list :path path :exact (and (file-regular-p (car entry)) (car entry))
                                        :requires (romacs-live--history 'require entry)
                                        :provides (romacs-live--history 'provide entry)))
          :layouts (romacs-live--layouts files))))

(defun romacs-live--read-dependent (record)
  "Dependent RECORD with its file's forms, old and new, if it still reads."
  (let ((text (romacs-live--text (cdr (romacs-live--read-file (plist-get record :exact))))))
    (append (car (plist-get (romacs-live--parse (list :files (list (list :path (plist-get record :path) :text text :old text))))
                            :files))
            record)))

(defun romacs-live--plan-now (survey)
  "The plan of SURVEY (`romacs-live-survey') for the session as it is."
  (let ((survey (romacs-live--parse survey)))
    (romacs-live-plan survey (romacs-live--session (plist-get survey :files)))))

(provide 'romacs-live-source)
;;; romacs-live-source.el ends here
