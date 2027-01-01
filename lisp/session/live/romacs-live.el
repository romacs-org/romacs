;;; romacs-live.el --- Load changed Lisp into the running session  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-live-update' makes the running session's Lisp equal to a
;; source's: landed beta, a branch or commit, a worktree, or a set of
;; files.  The session is its build (its runtime root's build.json) plus
;; the files of `romacs-live-ledger', each at a git blob.  What it has
;; loaded of a file is the ledger's blob, else the build's own copy, which
;; an install never changes; so only the files whose content differs from
;; what the session has are loaded, all of them, in the order their
;; `require's give.  A session without a build.json takes named files only.
;;
;; An update is a survey, a plan, then an apply.  The survey (git, the
;; files' two texts) is data and runs in a worker VM in an interactive
;; session.  The plan in romacs-live-plan.el compares both texts as
;; definitions (romacs-live-forms.el) and decides what each
;; changed definition needs; it refuses the whole update for a struct
;; whose layout changed, a runtime epoch or a `lisp/vm/' file.  The apply
;; loads each file by its library name from the content store
;; (`romacs-live-directory', one directory a blob), so the compiled-Lisp
;; store keys it the same in every process and compiles it off the main
;; VM, and handles what a plain `load' leaves wrong
;; (romacs-live-effects.el):
;; - a keymap the file defines keeps its object, which takes the new
;;   map's contents, so every buffer, derived map and text property that
;;   holds it has the new keys; the keys the user bound stay;
;; - an option the user left alone takes its new default;
;; - a `defvar' keeps its value, but for a literal nobody changed;
;; - a face nobody customized takes its new spec;
;; - advice and the user's hook functions stay, as `load' keeps them.
;; A file the session has not loaded is staged: its directory goes first
;; on `load-path', so a later `require' gets it.  romacs-live-report.el
;; shows the ledger and the changes, file by file and definition by definition;
;; romacs-live-restart.el takes the files across a restart.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xdg)
(require 'romacs-live-forms)
(require 'romacs-live-plan)
(require 'romacs-live-source)
(require 'romacs-live-effects)

(declare-function isolate-spawn "isolate" (function &rest args))
(declare-function isolate-on-done "isolate" (future callback))
(declare-function isolate-await "isolate" (future &optional timeout))
(declare-function isolate-main-p "isolate" ())
(declare-function romacs-mcp-defer "romacs-mcp-peer" (poll &optional deadline cleanup))
(declare-function romacs-mcp-check-instance "romacs-mcp-peer" (arguments))

(defgroup romacs-live nil
  "Loading changed Lisp into the running session."
  :group 'lisp
  :prefix "romacs-live-")

(defcustom romacs-live-repository nil
  "The git repository `romacs-live-update' takes a branch or commit from.
nil means the repository of the current buffer's directory, when it is a
Romacs source tree."
  :type '(choice (const nil) directory))

(defcustom romacs-live-store-keep-days 7
  "Days a content store directory no session image names is kept after
it was last used: a session with live files marks its own as used when it
updates and every hour, so a reset of another one keeps them."
  :type 'natnum)

(defcustom romacs-live-directory nil
  "The content store of live-loaded files; nil means romacs/live-lisp/
under the XDG state directory."
  :type '(choice (const nil) directory))

(require 'romacs-live-report)

(defvar romacs-live-mode-line nil
  "The mode line's mark of the ledger, or nil when it is empty.")
(put 'romacs-live-mode-line 'risky-local-variable t)

(defvar romacs-live-keymap-defaults-function #'romacs-live--worker-keymap-defaults
  "Function given (FILES LIBRARY VARIABLES CALLBACK): call CALLBACK with an
alist of each keymap variable in VARIABLES to its bindings as LIBRARY alone
makes them, flattened (`romacs-live-keymap-flat'), after loading
FILES; or with nil when that cannot be known.  nil: never known.")

(defvar romacs-live--running nil "The update in progress, or nil.")

(defvar romacs-live-last-source nil
  "The source of the last update from one (`romacs-live-survey''s
`:source'): where `romacs-live-test' finds the suites.")

;;;; The content store

(defun romacs-live--store ()
  (file-name-as-directory
   (expand-file-name (or romacs-live-directory
                         (expand-file-name "romacs/live-lisp/" (xdg-state-home))))))

(defun romacs-live--store-put (blob name bytes)
  "Keep BYTES, content BLOB, in the store once, as NAME (its file name
relative to its `load-path' directory); return its file."
  (let ((file (expand-file-name name (expand-file-name blob (romacs-live--store)))))
    (unless (file-exists-p file)
      (with-file-modes #o700 (make-directory (file-name-directory file) t))
      (require 'romacs-replace-file)
      (let ((coding-system-for-write 'no-conversion))
        (romacs-replace-file-private file bytes)))
    ;; Used now: a reset elsewhere keeps it from here.  The blob's own
    ;; directory, whatever subdirectory a qualified name puts the file in.
    (ignore-errors (set-file-times (expand-file-name blob (romacs-live--store))))
    file))

(defun romacs-live--store-dir (file)
  "The directory of the blob FILE is a copy of, or nil when FILE is nil or
no store copy."
  (let ((store (romacs-live--store)))
    (and file (string-prefix-p store file)
         (expand-file-name (car (split-string (substring file (length store)) "/")) store))))

(defun romacs-live--entry-dirs (entry)
  "The store directories ledger ENTRY needs: its copy's, and that of the
copy the session loaded before one that failed."
  (delq nil (list (plist-get entry :dir) (romacs-live--store-dir (plist-get entry :applied)))))

;;;; Pruning the store

(declare-function warm-restart--directory "warm-restart-paths" ())
(declare-function romacs-restart--directory "warm-restart-launch" ())
(declare-function romacs-checkpoint--directory "romacs-checkpoint-write" ())

(defvar romacs-live--touch-timer nil
  "The hourly timer marking the ledger's store directories used.")

(defun romacs-live--touch-ledger ()
  "Mark the store directories the ledger names used now."
  (warm-restart-locally
    (dolist (dir (mapcan #'romacs-live--entry-dirs (plist-get romacs-live-ledger :entries)))
      (when (file-directory-p dir) (ignore-errors (set-file-times dir))))))

(defun romacs-live--keep-touching ()
  "Mark the ledger's directories used now, and hourly while it has entries."
  (romacs-live--touch-ledger)
  (cond ((and (plist-get romacs-live-ledger :entries) (not romacs-live--touch-timer))
         ;; Hourly: well inside the shortest keep time, a day.
         (setq romacs-live--touch-timer (run-at-time 3600 3600 #'romacs-live--touch-ledger)))
        ((and (not (plist-get romacs-live-ledger :entries)) romacs-live--touch-timer)
         (cancel-timer romacs-live--touch-timer)
         (setq romacs-live--touch-timer nil))))

(defun romacs-live--imaged-blobs ()
  "The store blobs the session images on disk name: a restart's pending
image, a claimed one, a rollback's; `unreadable' when an image could not be
read, whose blobs are then unknown."
  (require 'warm-restart)
  ;; The store's path as an image prints it: `prin1''s escapes in place.
  (let ((pattern (concat (regexp-quote (substring (prin1-to-string (romacs-live--store)) 1 -1))
                         "\\([0-9a-f]\\{40,64\\}\\)/"))
        (blobs nil))
    (catch 'unreadable
      (dolist (dir (list (warm-restart--directory) (romacs-checkpoint--directory) (romacs-restart--directory)))
        (when (file-directory-p dir)
          (dolist (image (directory-files dir t "\\.image\\'"))
            (with-temp-buffer
              (set-buffer-multibyte nil)
              ;; Gone since the listing (a restore renamed it) or unread:
              ;; nothing is known safe to delete.
              (unless (ignore-errors (insert-file-contents-literally image) t)
                (throw 'unreadable 'unreadable))
              (goto-char (point-min))
              (while (re-search-forward pattern nil t)
                (push (match-string 1) blobs))))))
      (delete-dups blobs))))

(defun romacs-live-prune-store (&optional days)
  "Delete the content store's blob directories nothing needs: none a
session image names, none the ledger names, none used in the last DAYS
\(default `romacs-live-store-keep-days', at least one).  Nothing goes
when a session image cannot be read.  The deleted directories."
  (warm-restart-locally (romacs-live--prune (max 1 (or days romacs-live-store-keep-days)))))

(defun romacs-live--prune (days)
  "Prune the store of what was last used over DAYS ago (`romacs-live-prune-store')."
  (let* ((store (romacs-live--store))
         (imaged (romacs-live--imaged-blobs))
         (named (append (and (listp imaged) imaged)
                        (mapcar #'file-name-nondirectory
                                (mapcan #'romacs-live--entry-dirs (plist-get romacs-live-ledger :entries)))))
         (old (time-subtract nil (days-to-time days)))
         (removed nil))
    (when (and (file-directory-p store) (listp imaged))
      (dolist (dir (directory-files store t "\\`[0-9a-f]\\{40,64\\}\\'"))
        (unless (or (member (file-name-nondirectory dir) named)
                    (time-less-p old (file-attribute-modification-time (file-attributes dir))))
          (when (ignore-errors (delete-directory dir t) t)
            (push dir removed)))))
    removed))

;;;; Apply

(defun romacs-live--load-name (path roots)
  "PATH's file name relative to the deepest `load-path' directory holding
its build copy: the name `load' and `require' find it by, a qualified one
\(semantic/wisent/grammar.el) for a file below a directory on the path.
Its base name when no directory holds it."
  (let ((places (if (string-prefix-p "lisp/" path)
                    (mapcar (lambda (root) (expand-file-name (substring path 5) root)) roots)
                  (list (expand-file-name path))))
        (best nil))
    (dolist (dir load-path)
      (when (stringp dir)
        (let ((dir (file-name-as-directory (expand-file-name dir))))
          (dolist (place places)
            (when (and (string-prefix-p dir place) (or (null best) (< (- (length place) (length dir)) (length best))))
              (setq best (substring place (length dir))))))))
    (or best (file-name-nondirectory path))))

(defun romacs-live--forget-history (keep path roots previous)
  "Drop the load-history entries of PATH's other copies than KEEP, so one
entry says what the session has of it: PREVIOUS, the name it was loaded
by before, and any other copy of the build's or the ledger's."
  (let ((stored (make-hash-table :test #'equal)))
    ;; Two paths can share a file, the first one's.
    (dolist (entry (reverse (plist-get romacs-live-ledger :entries)))
      (puthash (plist-get entry :file) (plist-get entry :path) stored))
    (setq load-history
          (cl-remove-if (lambda (entry)
                          (let ((file (car-safe entry)))
                            (and (stringp file) (not (equal file keep))
                                 (equal (or (and (equal file previous) path)
                                            (car (rassoc file romacs-live--retired))
                                            (romacs-live--relative file roots)
                                            (gethash file stored)
                                            file)
                                        path))))
                        load-history))))

(defun romacs-live--foreign-setq-warnings (record)
  "Warnings for RECORD's top-level `setq's of variables other files define."
  (let ((defined (cl-loop for (key) in (car (romacs-live-forms-definitions (plist-get record :forms)))
                          when (memq (car key) '(variable constant option keymap)) collect (cadr key))))
    (mapcar (lambda (var) (format "sets %s, a variable another file defines" var))
            (romacs-live-forms-foreign-setqs (plist-get record :forms) defined))))

(defun romacs-live--entry-fields (record store label)
  "The ledger entry RECORD's file makes, its copy STORE, from LABEL's source
unless RECORD names its own; its `:state' still to add
\(`romacs-live--partial' while it loads)."
  (let ((path (plist-get record :path)))
    (list :path path :file store :dir (directory-file-name (expand-file-name (plist-get record :new) (romacs-live--store)))
          :base (plist-get record :base) :new (plist-get record :new)
          ;; The build's own copy, whatever patches came between.
          :origin (or (plist-get (romacs-live--entry path) :origin) (plist-get record :build-blob))
          :source (or (plist-get record :source) label) :time (float-time))))

(defun romacs-live--partial (entry record loaded-as)
  "Ledger ENTRY while RECORD's file has not loaded whole.
The session has the copy LOADED-AS, a load-history name or nil; but what
the ledger's entry has, when that is a partial one already."
  (let* ((before (romacs-live--entry (plist-get record :path)))
         (again (and (eq (plist-get before :state) 'partial) before)))
    (append (list :state 'partial :new (or (plist-get record :new) (plist-get entry :new))
                  :macros (or (plist-get record :macros) (plist-get again :macros))
                  :made (plist-get again :made) :ended (plist-get again :ended))
            (cond ((romacs-live--unknown-p again) nil)
                  (again (list :applied (plist-get again :applied)))
                  (t (list :applied (and (romacs-live--store-dir loaded-as) loaded-as))))
            (cl-loop for (key value) on entry by #'cddr
                     unless (memq key '(:state :new :ended :macros :made :applied)) append (list key value)))))

(defun romacs-live--record-keymaps (record entry)
  "The keymap variables RECORD's file, load-history's ENTRY, makes.
A dependent is planned without its forms: its file is read when they decide."
  (romacs-live--keymap-variables
   entry (lambda ()
           (let ((record (if (or (plist-get record :forms) (not (eq (plist-get record :action) 'dependent))) record
                           ;; Unreadable, its load says so.
                           (ignore-errors (romacs-live--read-dependent record)))))
             (append (plist-get record :old-forms) (plist-get record :forms))))))

(defun romacs-live--reload (record name loaded-p defaults roots)
  "Load RECORD by NAME, updating keymaps, values and load history.
LOADED-P names the previous copy.  DEFAULTS and ROOTS come from the plan."
  (let* ((path (plist-get record :path))
         ;; Its entry now: a file loaded before it may have loaded it too.
         (entry (assoc loaded-p load-history))
         (values (romacs-live--before-values entry record (plist-get (romacs-live--entry path) :made)))
         (exact (plist-get record :exact))
         (target (or exact (locate-file (file-name-sans-extension name) load-path (get-load-suffixes))))
         (keymaps nil) (start (float-time)) (keymap-rows nil)
         (value-rows nil) (ended nil)
         (failure (condition-case err
                      (progn
                        (unwind-protect
                            (progn (setq keymaps (romacs-live--before-keymaps
                                                  (romacs-live--record-keymaps record entry)
                                                  (if defaults (cdr (assoc path defaults)) :unknown)))
                                   ;; Unbound, the load makes each anew.
                                   (dolist (item keymaps) (makunbound (car item)))
                                   (load (or exact (file-name-sans-extension name)) nil t)
                                   (setq ended t))
                          ;; Whatever happened, every map is bound again.
                          (setq keymap-rows (romacs-live--after-keymaps keymaps entry)))
                        (setq value-rows (romacs-live--after-values values))
                        nil)
                    (error (error-message-string err))
                    (quit "stopped by C-g")))
         (ms (round (* 1000 (- (float-time) start))))
         ;; The load's own entry, wherever an after-load hook's
         ;; loads put theirs.
         (loaded-as (if (assoc target load-history) target (car-safe (car load-history)))))
    (when (and (not failure) (stringp loaded-as)) (romacs-live--forget-history loaded-as path roots loaded-p))
    (list :ms ms :ended ended :keymaps keymap-rows :values value-rows
          :warnings (romacs-live--foreign-setq-warnings record) :error failure)))

(defun romacs-live--owe (record)
  "Owe a load to the users RECORD's macros have, those loaded by now too."
  (romacs-live--set-owed (delete-dups (append (plist-get romacs-live-ledger :owed) (plist-get record :users)
                                              (and (plist-get record :macros) (romacs-live--users record (romacs-live--session nil)))
                                              nil))))

(defun romacs-live--load (record loaded label defaults roots)
  "Load RECORD's file over the session, handling what a `load' leaves
wrong; its report row.  A file loads by its name on `load-path': a store
copy from its directory, put first; a file back to its build's content
from the build's tree, once its copy's directory is gone."
  (let* ((path (plist-get record :path))
         (before (romacs-live--entry path))
         (loaded-p (gethash path loaded))
         (action (if (and (eq (plist-get record :action) 'revert) (not loaded-p)) 'unstage (plist-get record :action)))
         (name (romacs-live--load-name path roots))
         (store (and (memq action '(load stage)) (plist-get record :exact)))
         (fields (and store (romacs-live--entry-fields record store label)))
         (record (if (eq action 'dependent) (romacs-live--read-dependent record) record))
         (row (romacs-live--report-row record action)))
    (pcase action
      ((or 'stage 'unstage)
       (romacs-live--set-entry (if fields (append fields (list :state 'staged)) (list :path path)))
       (setq romacs-live--retired (assoc-delete-all path romacs-live--retired))
       row)
      (_
       (let ((partial (and-let* ((entry (cond (fields)
                                              ;; Back to the build: from its tree, not the store.
                                              ((and before (eq action 'revert)) (plist-put (copy-sequence before) :dir nil))
                                              (before))))
                        (romacs-live--partial entry record loaded-p))))
         ;; Said before the load, taken back after: a stop between leaves it.
         (romacs-live--owe record)
         (when (and partial (not (eq action 'dependent))) (romacs-live--set-entry partial))
         (let* ((held (romacs-live--literals-made record))
                (result (romacs-live--reload record name loaded-p defaults roots))
                (made (cl-set-difference (romacs-live--literals-made record) held :test #'equal)))
           ;; It may have loaded a user of its old macro itself.
           (romacs-live--owe record)
           (if (or (plist-get result :error) (cl-some (lambda (row) (plist-get row :error)) (plist-get result :values)))
               (if partial (progn (plist-put partial :made (append made (plist-get partial :made)))
                                 (when (plist-get result :ended) (plist-put partial :ended t))
                                 (romacs-live--set-entry partial))
                 (romacs-live--set-owed (cl-adjoin path (plist-get romacs-live-ledger :owed) :test #'equal)))
             (setq romacs-live--retired (assoc-delete-all path romacs-live--retired))
             (romacs-live--set-owed (remove path (plist-get romacs-live-ledger :owed)))
             (unless (or (eq action 'dependent) (romacs-live--unknown-p partial))
               (romacs-live--set-entry (if fields (append fields (list :state 'loaded)) (list :path path)))))
           (append row result)))))))

(defun romacs-live--delete (record loaded)
  "Retire RECORD from replay, keeping the identity of its LOADED code."
  (let* ((path (plist-get record :path))
         (entry (romacs-live--entry path))
         (file (or (gethash path loaded) (car (assoc (plist-get entry :file) load-history))))
         (action (if (and entry (not file)) 'unstage 'deleted))
         (row (romacs-live--report-row record action)))
    (when entry
      ;; What a partial one left stays: only a restart takes it away.
      (unless (eq (plist-get entry :state) 'partial)
        (romacs-live--set-entry (list :path path))
        (when file (setf (alist-get path romacs-live--retired nil nil #'equal) file)))
      (setq row (plist-put row :warnings (list (romacs-live--retirement-warning file)))))
    row))

(defun romacs-live--gone (rows)
  "The functions the report ROWS say their files no longer define and no
loaded file does: those another file defines (moved, or defined twice)
are not gone."
  (let ((load-history (if romacs-live--retired
                          (cl-remove-if (lambda (item) (rassoc (car item) romacs-live--retired)) load-history)
                        load-history)))
    (cl-loop for row in rows
             append (cl-loop for key in (plist-get (plist-get row :diff) :removed)
                             when (and (memq (car key) '(function macro)) (fboundp (cadr key))
                                       (not (symbol-file (cadr key) 'defun)))
                             collect (cadr key)))))

(defun romacs-live-apply (plan &optional unbind-gone)
  "Load PLAN's files; the report, a plist: `:label', `:rows' (one a file),
`:gone' (functions no file defines any more), `:unbound', `:warnings',
`:failed' (the file that stopped the update, or nil) and `:ms'.  An
update stops at a file that signals; the files after it are not loaded.
PLAN is the session's as it is (`romacs-live--plan-now').
UNBIND-GONE: `fmakunbound' the gone functions (a function, asked with
their list, or t)."
  (let* ((roots (romacs-live--roots))
         (loaded (romacs-live--loaded roots))
         (defaults (plist-get plan :keymap-defaults)))
    ;; A caller supplying its own plan may still have copies to write.
    (let* ((history load-history)
           (records (romacs-live--store-files (plist-get plan :records) roots)))
      (unless (eq history load-history) (error "Files loaded while storing copies, plan the update again"))
      (romacs-live--apply-records (append (list :records records) plan) loaded defaults roots (float-time) unbind-gone))))

(defun romacs-live--store-files (files roots)
  "FILES with each new copy written under ROOTS and named by `:exact'.
Writing can let another turn run.  Decide which copies need loading only
once all are written."
  (mapcar (lambda (file)
            (let ((blob (plist-get file :new)) (action (plist-get file :action)))
              (if (or (not blob) (plist-get file :exact)
                      (if action (not (memq action '(load stage))) (equal blob (plist-get file :build-blob))))
                  file
                (let ((name (romacs-live--load-name (plist-get file :path) roots)))
                  (append (list :exact (romacs-live--store-put blob name (plist-get file :bytes))) file)))))
          files))

(defun romacs-live--apply-records (plan loaded defaults roots start unbind-gone)
  "Load PLAN's records with LOADED, DEFAULTS and ROOTS, begun at START,
and UNBIND-GONE; the report (`romacs-live-apply')."
  (let ((rows nil) (failed nil))
    (romacs-live--set-owed (plist-get plan :owed))
    (cl-loop for record in (plist-get plan :records)
             until failed
             do (if (memq (plist-get record :action) '(deleted unstage))
                    (push (romacs-live--delete record loaded) rows)
                  (let ((row (romacs-live--load record loaded (plist-get plan :label) defaults roots)))
                    (push row rows)
                    (when (plist-get row :error) (setq failed (plist-get row :path))))))
    (setq rows (nreverse rows))
    (let* ((gone (romacs-live--gone rows))
           (unbound (and gone unbind-gone
                         (or (eq unbind-gone t) (condition-case nil (funcall unbind-gone gone) (quit nil)))
                         (progn (mapc #'fmakunbound gone) gone))))
      (list :label (plist-get plan :label) :rows rows :gone gone :unbound unbound
            :warnings (plist-get plan :warnings) :failed failed
            :ms (round (* 1000 (- (float-time) start)))))))

;;;; The update

(defun romacs-live--worker-p ()
  (and (not noninteractive) (fboundp 'isolate-spawn) (fboundp 'isolate-main-p) (isolate-main-p)))

(defun romacs-live--survey-then (request callback)
  "Survey REQUEST in a worker VM, or here in batch; CALLBACK gets the
survey, or signals' text as (:error TEXT), in whatever buffer is current
then: from a local directory."
  (let ((source (plist-get request :source))
        (answer (lambda (thunk)
                  (warm-restart-locally
                    (funcall callback (condition-case err (funcall thunk)
                                        (error (list :error (error-message-string err)))))))))
    (cond
     ((eq (plist-get source :kind) 'ledger)
      ;; A replay reads the store and the build's own files: no git.
      (funcall answer (lambda () (romacs-live--replay-survey (plist-get source :ledger)))))
     ((romacs-live--worker-p)
      (isolate-on-done (isolate-spawn 'romacs-live-survey request :require '(romacs-live-source))
                       (lambda (future) (funcall answer (lambda () (isolate-await future 0))))))
     (t (funcall answer (lambda () (romacs-live-survey request)))))))

(defun romacs-live--keymaps (plan)
  "The keymaps PLAN's files make anew, each file's as (PATH FILE VARIABLES).
Not those of a file edited where the session loaded it from: its old text,
which had the library's keys, is gone."
  (let ((loaded (romacs-live--loaded (romacs-live--roots))))
    (cl-loop for r in (plist-get plan :records)
             for file = (gethash (plist-get r :path) loaded)
             for vars = (and (memq (plist-get r :action) '(load revert dependent))
                             (or (plist-get r :old) (not (eq (plist-get r :action) 'load)))
                             (romacs-live--record-keymaps r (assoc file load-history)))
             when vars collect (list (plist-get r :path) file vars))))

(defun romacs-live--worker-keymap-defaults (files library variables callback &optional again)
  "`romacs-live-keymap-defaults-function' in a worker VM: the world alone,
FILES loaded, then LIBRARY.  A worker that finds the world older than the
Lisp tree, edited since, makes the session forget it: AGAIN, from source."
  (if (not (and (not noninteractive) (fboundp 'isolate-spawn) (isolate-main-p)))
      (funcall callback nil)
    (condition-case nil
        (isolate-on-done
         (isolate-spawn 'romacs-live-library-keymaps files library variables :require '(romacs-live-effects) :fresh t)
         (lambda (future)
           (let* ((refused nil)
                  (defaults (condition-case nil (isolate-await future 0)
                              (isolate-world-unavailable (setq refused (not again)) nil)
                              (error nil))))
             (if refused (romacs-live--worker-keymap-defaults files library variables callback t)
               (funcall callback defaults)))))
      (error (funcall callback nil)))))

(defun romacs-live--defaults-then (keymaps callback)
  "Give CALLBACK the library defaults of KEYMAPS (`romacs-live--keymaps'),
an alist by path."
  (let ((ledger (mapcar (lambda (e) (plist-get e :file)) (plist-get romacs-live-ledger :entries)))
        (pending (length keymaps)) (results nil))
    (pcase-dolist (`(,path ,file ,vars) keymaps)
      (funcall romacs-live-keymap-defaults-function (remove file ledger) file vars
               (lambda (defaults)
                 (when defaults (push (cons path defaults) results))
                 (when (zerop (cl-decf pending)) (funcall callback results)))))))

(cl-defun romacs-live--plan-then (survey callback &optional asked defaults (tries 3))
  "Give CALLBACK the plan of SURVEY for the session as it is then, with
`:keymap-defaults', its keymaps' library defaults.  Those take a wait, in
which another turn may load files: the plan is made anew after it, with the
DEFAULTS of the keymaps ASKED for, or with new ones when it has others,
TRIES times."
  (warm-restart-locally
    (let* ((plan nil)
           (keymaps (condition-case err
                        (progn (setq plan (romacs-live--plan-now survey))
                               (and romacs-live-keymap-defaults-function (not (plist-get plan :refusals)) (romacs-live--keymaps plan)))
                      ((error quit) (setq plan (list :refusals (list (romacs-live--stopped err)))) nil))))
      (cond ((or (null keymaps) (equal keymaps asked)) (funcall callback (append plan (list :keymap-defaults defaults))))
            ((zerop tries) (funcall callback '(:refusals ("Files kept loading while the update waited: restart to finish"))))
            (t (romacs-live--defaults-then
                keymaps (lambda (defaults) (romacs-live--plan-then survey callback keymaps defaults (1- tries)))))))))

(defun romacs-live--apply-report (plan unbind-gone)
  "Report PLAN's refusal or the outcome of applying it with UNBIND-GONE."
  (if (plist-get plan :refusals)
      (romacs-live--plan-report plan)
    (condition-case err
        (append (romacs-live-apply plan unbind-gone) (list :dropped (plist-get plan :dropped)))
      ((error quit) (list :stopped (romacs-live--stopped err))))))

(defun romacs-live-start (source callback &rest options)
  "Update the session from SOURCE (`romacs-live-survey''s `:source') and
call CALLBACK with the report, or with (:refusals REASONS) when nothing
loaded.  OPTIONS: `:plan-only' (CALLBACK gets the plan's summary, nothing
loads) and `:unbind-gone' (as `romacs-live-apply')."
  (when romacs-live--running (user-error "A live update is already running"))
  (setq romacs-live--running source)
  (let* ((settled nil)
         (finish (lambda (report)
                   (setq report (append report (list :unfinished (romacs-live--unfinished romacs-live-ledger)))
                         romacs-live--running nil romacs-live-last-report report)
                   (romacs-live--refresh-mode-line)
                   ;; The tree the ledger came from: where its suites are.
                   (when (and (cl-some (lambda (r) (memq (plist-get r :action) '(load stage revert dependent)))
                                       (plist-get report :rows))
                              (not (plist-get report :plan))
                              (not (eq (plist-get source :kind) 'ledger)))
                     (setq romacs-live-last-source source))
                   ;; The callback may start another update before it signals.
                   (setq settled t)
                   (funcall callback report))))
    (condition-case err
        (romacs-live--survey-then
         (warm-restart-locally (romacs-live--request source))
         (lambda (survey)
           (condition-case err
               (if (plist-get survey :error)
                   (funcall finish (list :refusals (list (plist-get survey :error))))
                 (if (plist-get options :plan-only)
                     (funcall finish (romacs-live--plan-report (romacs-live--plan-now survey)))
                   (condition-case err
                       (let ((files (romacs-live--store-files (plist-get survey :files) (romacs-live--roots))))
                         (setq survey (append (list :files files) survey)))
                     ((error quit) (setq survey nil) (funcall finish (list :stopped (romacs-live--stopped err)))))
                   (when survey
                     (romacs-live--plan-then
                      survey (lambda (plan)
                               (funcall finish (romacs-live--apply-report plan (plist-get options :unbind-gone))))))))
             ((error quit)
              (if settled (signal (car err) (cdr err))
                (funcall finish (list :refusals (list (romacs-live--stopped err)))))))))
      ((error quit)
       (unless settled (setq romacs-live--running nil))
       (signal (car err) (cdr err))))))

(defun romacs-live--stopped (condition)
  "What CONDITION, an error or a quit, says of the update it stopped."
  (if (eq (car condition) 'quit)
      "Stopped by C-g: the ledger says what loaded"
    (error-message-string condition)))

(defun romacs-live--repository ()
  "The repository a branch or commit comes from."
  (or romacs-live-repository
      (when-let* ((top (locate-dominating-file default-directory #'romacs-live--tree-p)))
        (expand-file-name top))
      (user-error "No repository: set `romacs-live-repository' or update from a worktree")))

(defun romacs-live-source (text &optional repository)
  "The source TEXT names: an existing directory is a worktree, an existing
file a file, anything else a branch or commit of REPOSITORY: this
machine's, whatever directory is current."
  (warm-restart-locally
    (let ((file (expand-file-name text)))
      (cond ((and (file-directory-p file) (romacs-live--tree-p file))
             (list :kind 'worktree :directory file))
            ((file-regular-p file) (list :kind 'files :files (list file)))
            (t (list :kind 'rev :rev text :repository (or repository (romacs-live--repository))))))))

;;;; Back to the build

;;;###autoload
(defun romacs-session-reset-target ()
  "The installed build a reset goes to: the one the server watches
\(`romacs-server-build-watch'), else this session's own executable with
its runtime (`warm-restart--target'): never another build, one a restart
command names or one beside the runtime."
  (let ((watch (bound-and-true-p romacs-server-build-watch)))
    (if (and (stringp watch) (warm-restart-locally (file-exists-p watch)))
        watch
      (expand-file-name invocation-name invocation-directory))))

;;;###autoload
(defun romacs-session-reset (&optional keep-buffers)
  "Restart onto the installed build with a fresh session: its image and
init only, no live files (`romacs-live-ledger'), kill ring or registers;
histories and recent files are savehist's and recentf's, and stay.  The
content store loses what no session needs (`romacs-live-prune-store').
Unsaved text is carried, as every restart carries it, and so are agent
sessions and the keeper's terminals, the user's work outside the session.
With a prefix argument, KEEP-BUFFERS: the file buffers and their windows
too.  The same supervised restart as
`romacs-restart', once the editor is idle (`warm-restart-request')."
  (interactive (list current-prefix-arg))
  (require 'warm-restart)
  (let ((target (romacs-session-reset-target))
        (live (length (plist-get romacs-live-ledger :entries))))
    (when (or (not (called-interactively-p 'any))
              (yes-or-no-p (romacs-icons-question 'delete (format "Reset onto %s%s, dropping the kill ring and registers%s? "
                                                                  (abbreviate-file-name target)
                                                                  (if (> live 0) (format " without its %d live files" live) "")
                                                                  (if keep-buffers "" " and every buffer but unsaved ones")))))
      (warm-restart-request :target target :fresh (if keep-buffers 'buffers 'unsaved))
      ;; What no session needs goes from the store with the reset.
      (romacs-live-prune-store)
      (message "Resetting once the editor is idle"))))

;;;; Interactive updates

;;;###autoload
(defun romacs-live-ledger ()
  "Show what this session runs beyond its build, and the last update."
  (interactive)
  (with-current-buffer (get-buffer-create "*romacs-live*")
    (romacs-live-ledger-mode)
    (romacs-live-ledger-refresh)
    (pop-to-buffer (current-buffer))))

(defun romacs-live--refresh-mode-line ()
  "Show the ledger's mark in the mode line while there is one, its store
directories marked used."
  (romacs-live--keep-touching)
  (let ((ledger romacs-live-ledger))
    (setq romacs-live-mode-line
          (and ledger (romacs-live--mode-line-mark ledger (make-mode-line-mouse-map 'mouse-1 #'romacs-live-ledger))))
    (when (and ledger (not (and (listp global-mode-string) (memq 'romacs-live-mode-line global-mode-string))))
      ;; A list headed by a string: one headed by a symbol is a conditional.
      (setq global-mode-string (append (cond ((null global-mode-string) (list ""))
                                             ((and (listp global-mode-string) (stringp (car global-mode-string)))
                                              global-mode-string)
                                             (t (list "" global-mode-string)))
                                       '(romacs-live-mode-line))))
    (force-mode-line-update t)))

;;;###autoload
(defun romacs-live-update (source &optional unbind-gone)
  "Load into this session the Lisp SOURCE has that it lacks.
SOURCE is beta, a branch or a commit of `romacs-live-repository', a
worktree directory, or a file.  Every file whose content differs from
what the session loaded loads, in dependency order; a file the session has
not loaded waits, first on `load-path'.  With a prefix argument
\(UNBIND-GONE), offer to unbind the functions the files no longer define.
The report is in the *romacs-live* buffer (`romacs-live-ledger')."
  (interactive (list (read-string (format-prompt "Live update from (beta, a branch, a worktree or a file)" "beta")
                                  nil nil "beta")
                     current-prefix-arg))
  (romacs-live-start (if (stringp source) (romacs-live-source source) source)
                       (lambda (report)
                         (message "%s" (romacs-live-summary report))
                         (when (get-buffer "*romacs-live*")
                           (with-current-buffer "*romacs-live*" (romacs-live-ledger-refresh))))
                       :unbind-gone (and unbind-gone
                                         (lambda (gone) (y-or-n-p (format "Unbind %s? " (mapconcat #'symbol-name gone ", ")))))))

;;;; As an MCP tool

;;;###autoload
(defun romacs-live-mcp-update (arguments)
  "The `romacs_live_update' tool: ARGUMENTS name the source."
  (romacs-mcp-check-instance arguments)
  (let* ((files (gethash "files" arguments)) (text (gethash "source" arguments)) (repo (gethash "repository" arguments))
         (source (cond ((and files (> (length files) 0))
                        (list :kind 'files :files (warm-restart-locally
                                                     (mapcar (lambda (f) (expand-file-name f repo)) (append files nil)))))
                       (text (romacs-live-source text repo))
                       (t (user-error "Give source or files"))))
         (report nil))
    (romacs-live-start source (lambda (result) (setq report result))
                       :plan-only (eq (gethash "plan" arguments) t)
                       :unbind-gone (eq (gethash "unbindGone" arguments) t))
    (romacs-mcp-defer
     (lambda ()
       (when report
         (list (romacs-live--json (append (list :summary (romacs-live-summary report)) report))))))))

(provide 'romacs-live)
;;; romacs-live.el ends here
