;;; romacs-package.el --- package.el, off the main VM  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; package.el and package-vc.el install packages.  Romacs changes what they
;; do in three small ways, and nothing else:
;;
;; - In a session, a command the user runs that downloads goes to a worker VM,
;;   one at a time, so typing goes on; the session takes in what is on disk
;;   when it ends, and says so.  Lisp callers, `use-package' among them, and
;;   batch and startup run it where they call it, as GNU's do, since they
;;   expect the package afterwards.
;; - Nothing is byte compiled (`package--compile' goes away): a package loads
;;   from its source.
;; - The list of selected packages lives beside the packages, since nothing
;;   writes to the init.

;;; Code:

(require 'package)
(require 'cl-lib)
(require 'romacs-list)
(require 'romacs-replace-file)

(defvar package-vc-selected-packages)
(declare-function isolate-spawn "isolate")
(declare-function isolate-on-done "isolate")
(declare-function isolate-await "isolate")
(declare-function isolate-main-p "isolate")
(declare-function romacs-layer-notify "romacs-layer")

(defconst romacs-package--settings
  '(package-archives package-archive-priorities package-pinned-packages package-user-dir
    package-gnupghome-dir package-directory-list package-load-list package-check-signature
    package-selected-packages package-vc-selected-packages package-install-upgrade-built-in
    package-retention-policy package-review-policy url-proxy-services)
  "The options a worker installs under, as the session has them.")

(defun romacs-package--selected-file ()
  (expand-file-name "selected-packages.eld" package-user-dir))

(defun romacs-package--save-selected (&optional value)
  "`package--save-selected-packages', beside the packages.
VALUE nil is valid after startup: the last package was deleted."
  (when (or value after-init-time) (setq package-selected-packages value))
  ;; A worker reports what it changed (`romacs-package--job'); the session saves.
  (when (isolate-main-p)
    (make-directory package-user-dir t)
    (romacs-replace-file (romacs-package--selected-file)
                         (lambda ()
                           (let ((print-length nil) (print-level nil))
                             (prin1 package-selected-packages (current-buffer)))))))

(defun romacs-package--read-selected ()
  "The selected packages saved beside the packages, unless the user set them."
  (let ((file (romacs-package--selected-file)))
    (when (and (null package-selected-packages) (file-readable-p file))
      (setq package-selected-packages
            (with-temp-buffer (insert-file-contents file) (read (current-buffer)))))))

(defun romacs-package--user-selected-p (original name)
  "Infer a selection only for installations without a saved list.
An empty saved list leaves even the last orphan eligible for autoremove."
  (unless (and (null package-selected-packages)
               (file-exists-p (romacs-package--selected-file)))
    (funcall original name)))

(defun romacs-package--reload (old desc)
  "Reload libraries from OLD in the newly activated package DESC.
Activation already loaded its autoloads.  package.el's own reload looks for
the old files, which a worker has deleted by now."
  (let ((old (file-name-as-directory (expand-file-name old)))
        (new (package-desc-dir desc))
        (autoloads (package--autoloads-file-name desc)))
    (dolist (entry (reverse load-history))
      (when (and (stringp (car entry)) (string-prefix-p old (car entry)))
        (let ((file (expand-file-name (file-relative-name (car entry) old) new)))
          (unless (equal (package--library-stem file) autoloads)
            (load file t t t)))))))

(defun romacs-package--merge-selection (selected changes)
  "Apply the worker's (ADDED . REMOVED) CHANGES to the session's SELECTED."
  (cl-set-difference (cl-union (car changes) selected) (cdr changes)))

(defun romacs-package--activations (before packages)
  "Return (DESC . OLD-DIR) pairs to activate in PACKAGES order.
BEFORE maps package names to directories.  OLD-DIR is nil for a new package."
  (cl-loop for (name desc) in packages
           for old = (alist-get name before)
           unless (equal old (package-desc-dir desc))
           collect (cons desc old)))

(defun romacs-package--obsolete-dirs (before packages)
  "Return directories in BEFORE replaced or removed from PACKAGES.
Consult the package alist after activation, which can run package code."
  (cl-loop for (name . dir) in before
           for desc = (cadr (assq name packages))
           unless (equal dir (and desc (package-desc-dir desc)))
           collect dir))

(defun romacs-package--failures (name function &rest args)
  "Call FUNCTION on ARGS: nil, or a list of how NAME failed if it signals an error.
A quit goes on to the caller."
  (condition-case err (progn (apply function args) nil)
    (error (list (format "%s: %s" name (error-message-string err))))))

(defun romacs-package--read-descriptors ()
  "Read the installed packages again, or leave `package-alist' as it was.
A list cut short would pass for packages removed, now and the next time."
  (let ((before package-alist) (whole nil))
    (setq package-alist nil)
    (unwind-protect (progn (package-load-all-descriptors) (setq whole t))
      (unless whole (setq package-alist before)))))

(defun romacs-package--infer-selected ()
  "Infer a migrated installation's selection, without creating its file.
Autoremove can run before a menu status lookup infers it."
  (when (and package-alist (null package-selected-packages)
             (not (file-exists-p (romacs-package--selected-file))))
    (setq package-selected-packages (package--find-non-dependencies))))

(defun romacs-package--activate (desc old)
  "Activate DESC, then load from it what was loaded from the directory OLD, if any."
  (unless (package-activate-1 desc nil t)
    (error "Could not be activated"))
  (when old (romacs-package--reload old desc)))

(defun romacs-package--take-installed (before)
  "Activate what changed since BEFORE, names with their last directories.
Return what failed.  One package's error leaves the others to go on."
  (nconc
   (romacs-package--failures "Selected packages" #'romacs-package--infer-selected)
   (cl-loop for (desc . old) in (romacs-package--activations before package-alist)
            nconc (romacs-package--failures (package-desc-name desc)
                                            #'romacs-package--activate desc old))
   (dolist (dir (romacs-package--obsolete-dirs before package-alist))
     (setq load-path (delete (directory-file-name dir)
                             (delete (file-name-as-directory dir) load-path))))))

(defun romacs-package--refresh-menu ()
  "Show in an open package menu the lists just read.
With no archive contents, counting the upgrades would fetch them."
  (package-menu--post-refresh)
  (when package-archive-contents (package-menu--set-mode-line-format)))

(defun romacs-package--settled (&optional changes)
  "The session takes in what a worker left on disk: the descriptors and the
archives' contents, and CHANGES to the selected packages, as (ADDED . REMOVED).
A package with a new directory activates and loads from it what the old one had
loaded; a directory gone leaves `load-path'.  Return what failed, as strings."
  (let* ((before (cl-loop for (name desc) in package-alist
                          collect (cons name (package-desc-dir desc))))
         (unsaved (when (or (car changes) (cdr changes))
                    (romacs-package--failures
                     "Selected packages" #'romacs-package--save-selected
                     (romacs-package--merge-selection package-selected-packages changes))))
         (unlisted (romacs-package--failures "Package lists" #'package-read-all-archive-contents))
         (unread (romacs-package--failures "Installed packages" #'romacs-package--read-descriptors)))
    (append unsaved unlisted unread
            (unless unread (romacs-package--take-installed before))
            ;; The menu reads a missing list itself: a part of one, or a new fetch.
            (unless (or unlisted unread)
              (romacs-package--failures "Package menu" #'romacs-package--refresh-menu)))))

(defun romacs-package--crossing (argument)
  "Encode descriptors in ARGUMENT by name, version and directory or archive."
  (cond ((package-desc-p argument)
         (let ((dir (package-desc-dir argument)))
           (list :package (package-desc-name argument) (package-desc-version argument)
                 dir (unless dir (package-desc-archive argument)))))
        ((consp argument) (mapcar #'romacs-package--crossing argument))
        (t argument)))

(defun romacs-package--crossed (argument)
  "ARGUMENT back from `romacs-package--crossing', on the worker's descriptors."
  (cond ((eq (car-safe argument) :package)
         (pcase-let* ((`(,_ ,name ,version ,dir ,archive) argument)
                      (packages (if dir package-alist package-archive-contents)))
           (or (cl-find argument (alist-get name packages)
                        :key #'romacs-package--crossing :test #'equal)
               (user-error "Package %s-%s from %s is no longer available"
                           name (package-version-join version) (or dir archive)))))
        ((consp argument) (mapcar #'romacs-package--crossed argument))
        (t argument)))

(defun romacs-package--job (command args)
  "In a worker: run COMMAND on ARGS; what it changed in the selected
packages, as (ADDED . REMOVED): the session's list may have moved meanwhile."
  (package-initialize)
  (let* ((seed package-selected-packages)
         (result (apply command (mapcar #'romacs-package--crossed args))))
    ;; The menu already saved the user's choices before dispatch.  Its
    ;; transaction returns failed deletions, never a selection change.
    (if (eq command 'package-menu--perform-transaction)
        (when result (error "Could not delete %s" (string-join result ", ")))
      (cons (cl-set-difference package-selected-packages seed)
            (cl-set-difference seed package-selected-packages)))))

(defconst romacs-package--done
  '((package-install . "installed") (package-vc-install . "installed")
    (package-upgrade . "upgraded"))
  "What a command says of the package it worked on.")

(defun romacs-package--subject (argument)
  "The name to show for ARGUMENT, a package or its git URL."
  (capitalize (cond ((stringp argument) (file-name-base argument))
                    ((package-desc-p argument) (symbol-name (package-desc-name argument)))
                    (t (format "%s" argument)))))

(defun romacs-package--done-message (command args)
  "What the session says when COMMAND on ARGS has ended well."
  (let ((verb (alist-get command romacs-package--done))
        (removable (and (eq command 'package-menu--perform-transaction)
                        (package--removable-packages))))
    (cond (verb (format "%s %s ✅" (romacs-package--subject (car args)) verb))
          (removable
           (format "Packages updated ✅  Packages no longer needed: %d.  Type `%s' to remove them"
                   (length removable) (substitute-command-keys "\\[package-autoremove]")))
          (t "Packages updated ✅"))))

(defun romacs-package--notify (text &optional kind)
  "Say TEXT, which the user asked for a while ago: in *Messages*, and as a
toast that outlasts their typing."
  (let ((inhibit-message (fboundp 'romacs-layer-notify))) (message "%s" text))
  (when (fboundp 'romacs-layer-notify) (romacs-layer-notify text kind)))

(defun romacs-package--bindings ()
  "Package settings passed to a worker."
  (cl-loop for s in romacs-package--settings
           when (boundp s) collect (cons s (symbol-value s))))

(defun romacs-package--spawn (command args &optional prefix)
  "Run COMMAND on ARGS in a worker VM, with the prefix argument PREFIX: its future."
  (isolate-spawn 'romacs-package--job command (mapcar #'romacs-package--crossing args)
                 :name (symbol-name command)
                 :require '(romacs-package package-vc)
                 :bindings (cons (cons 'current-prefix-arg prefix)
                                 (romacs-package--bindings))))

(defvar romacs-package--queue nil
  "The (COMMAND PREFIX ORIGINAL POLICY . ARGS) waiting for dispatch; one runs at a time, as they share
the package directory and the selected list.")

(defvar romacs-package--running nil
  "A worker's future until the session has settled it, `review' during a
foreground job, or nil.")

(defun romacs-package--next ()
  "Start the next waiting job, unless one is running.
An error in starting it, or in a foreground job, is the caller's."
  (when (and romacs-package--queue (not romacs-package--running))
    (pcase-let ((`(,command ,prefix ,original ,policy . ,args) (pop romacs-package--queue)))
      ;; Only package-unpack knows which dependencies need review.  Give
      ;; it a user whenever the request or the current policy asks for one.
      (if (or policy package-review-policy)
          (let ((this-command nil) ; nested installs must finish before deletion
                (current-prefix-arg prefix)
                (package-review-policy (or policy package-review-policy)))
            (setq romacs-package--running 'review)
            (unwind-protect (apply original args)
              (setq romacs-package--running nil)))
        (setq romacs-package--running (romacs-package--spawn command args prefix))
        (isolate-on-done romacs-package--running
                         (lambda (done) (romacs-package--finish done command args)))))))

(defun romacs-package--failed-message (command args failures)
  "What the session says when COMMAND on ARGS ended with FAILURES, strings."
  (format "%s failed: %s" (cond ((eq command 'package-menu--perform-transaction) "Package transaction")
                                (args (romacs-package--subject (car args)))
                                (t command))
          (string-join failures "; ")))

(defun romacs-package--advance ()
  "Go on to the next waiting job after one ended.
Whoever asked for it is gone: its error is reported, and the job after it
starts, as it does when a foreground job quits."
  (when (and romacs-package--queue (not romacs-package--running))
    (let ((job (car romacs-package--queue)))
      (unwind-protect
          (condition-case err (romacs-package--next)
            (error (romacs-package--notify
                    (romacs-package--failed-message (car job) (nthcdr 4 job)
                                                    (list (error-message-string err)))
                    'error)))
        (romacs-package--advance)))))

(defun romacs-package--finish (done command args)
  "DONE, the future of COMMAND on ARGS, ended: take in the disk, whatever it
left, and say how it went.  The next job starts after that, or after a quit:
DONE stays `romacs-package--running' while packages load, as they can wait."
  (unwind-protect
      (let* ((changes nil)
             (failed (condition-case err (ignore (setq changes (isolate-await done)))
                       (error (list (error-message-string err)))))
             (failures (append failed (romacs-package--settled changes))))
        (if failures
            (romacs-package--notify (romacs-package--failed-message command args failures) 'error)
          (romacs-package--notify (romacs-package--done-message command args))))
    (setq romacs-package--running nil)
    (romacs-package--advance)))

(defun romacs-package--session-p ()
  "Whether this is a running session's main VM, where a worker can take a job."
  (and after-init-time (not noninteractive) (fboundp 'isolate-main-p) (isolate-main-p)))

(defun romacs-package--dispatch (command original &rest args)
  "Serialize interactive COMMAND in a session, else run ORIGINAL with ARGS."
  (if (not (and (romacs-package--session-p)
                (or (eq this-command command)
                    (eq command 'package-menu--perform-transaction))))
      (apply original args)
    ;; Its question must be asked here: a worker has no user.
    (when (eq command 'package-upgrade-all)
      (unless (or (null (car args)) (yes-or-no-p "Refresh the lists and upgrade all packages? "))
        (user-error "Nothing done"))
      (setq args nil))
    (when (eq command 'package-menu--perform-transaction)
      ;; Clear the submitted marks here, before the user can mark more.
      (remove-overlays (point-min) (point-max) 'pkg-menu-ov t))
    (setq romacs-package--queue
          (append romacs-package--queue
                  (list (cl-list* command current-prefix-arg original package-review-policy args))))
    (unwind-protect (romacs-package--next)
      (romacs-package--advance))
    ;; A nil return tells the menu to report success and count orphans now.
    (and (eq command 'package-menu--perform-transaction)
         romacs-package--running 'pending)))

(defvar romacs-package--refreshes nil
  "Pending archive refreshes by worker settings, including the package directory.")

(defun romacs-package--refresh ()
  "Share a cold archive fetch until the worker finishes, even if a waiter quits."
  (let ((settings (romacs-package--bindings)))
    (or (cdr (assoc settings romacs-package--refreshes))
        (let* ((future (romacs-package--spawn 'package-refresh-contents nil))
               (entry (cons (copy-tree settings) future)))
          (push entry romacs-package--refreshes)
          (isolate-on-done
           future (lambda (_)
                    (setq romacs-package--refreshes
                          (delq entry romacs-package--refreshes))))
          future))))

(defun romacs-package--archives-initialize (original)
  "`package--archives-initialize': a session with no lists yet fetches them in a
worker, whose errors are the caller's, and goes on when it has them."
  (when (and (romacs-package--session-p) (null package-archive-contents))
    (unless package--initialized (package-initialize))
    (unless package-archive-contents
      (message "Fetching the package lists...")
      (when-let* ((failures (romacs-package--settled (isolate-await (romacs-package--refresh)))))
        (error "%s" (string-join failures "; ")))))
  (funcall original))

;;;; The menu's columns

(defconst romacs-package--description-room 20
  "Columns the package menu's description has before another column goes.")

(defun romacs-package--menu-width ()
  "The columns of the package menu's narrowest window, in its text's size."
  (apply #'min (mapcar (lambda (window) (window-body-width window 'remap))
                       (or (romacs-list-windows (current-buffer)) '(nil)))))

(defconst romacs-package--spare-columns '(3 1)
  "The package menu's Archive and Version, in the order they go.")

(defvar-local romacs-package--fitted-width nil
  "Width last chosen automatically for this menu's Package column.")

(defun romacs-package--size-menu (_remember suffix)
  "Fit names and SUFFIX to the listing until the user resizes the column."
  (setq tabulated-list-padding (romacs-package--padding))
  (let ((column (aref tabulated-list-format 0)))
    (when (= (cadr column) (or romacs-package--fitted-width package-name-column-width))
      ;; Leave a space and two cells for the sort triangle in a fallback font.
      (let ((heading (+ (length "Package") 3 (if suffix (+ 2 (string-width suffix)) 0)))
            (width 0))
        (dolist (entry tabulated-list-entries)
          (setq width (max width (string-width (symbol-name (package-desc-name (car entry)))))))
        (setq romacs-package--fitted-width (max heading (min package-name-column-width width)))
        (setf (cadr column) romacs-package--fitted-width))))
  (romacs-package--fit-columns))

(defun romacs-package--fit-columns ()
  "Leave out the package menu's Archive, then its Version, for the description.
They go where its window is too narrow, and are sorted and filtered by all
the same.  One that is back is as wide as it was."
  (setq romacs-list-drawn-width (romacs-package--menu-width))
  (let ((spare (- romacs-list-drawn-width tabulated-list-padding romacs-package--description-room)))
    (dolist (n romacs-package--spare-columns)
      (let ((column (aref tabulated-list-format n)))
        (when-let* ((shown (plist-get (nthcdr 3 column) :shown))) (setf (nthcdr 1 column) shown))))
    (seq-doseq (column tabulated-list-format)
      (unless (eql (nth 1 column) 0)
        (cl-decf spare (+ (nth 1 column) (or (plist-get (nthcdr 3 column) :pad-right) 1)))))
    (dolist (n romacs-package--spare-columns)
      (when (< spare 0)
        (let ((column (aref tabulated-list-format n)))
          (cl-incf spare (1+ (nth 1 column)))
          (setf (nthcdr 1 column) (list 0 (nth 2 column) :pad-right 0 :shown (nthcdr 1 column))))))))

(defun romacs-package--marks ()
  "The package menu's marked rows, a table of each one's mark by its ID,
those a narrowing leaves out too."
  (let ((marks (make-hash-table :test #'eq)))
    (save-excursion
      (save-restriction
        (widen)
        (dolist (overlay (overlays-in (point-min) (point-max)) marks)
          (when (overlay-get overlay 'pkg-menu-ov)
            (goto-char (overlay-start overlay))
            (puthash (tabulated-list-get-id) (string (char-after)) marks)))))))

(defun romacs-package--mark-again (marks)
  "Give the package menu's rows their MARKS (`romacs-package--marks') again."
  (save-excursion
    (goto-char (point-min))
    (while (not (eobp))
      (if-let* ((mark (gethash (tabulated-list-get-id) marks))) (package-menu--put-mark mark)
        (forward-line)))))

(defun romacs-package--redraw ()
  "Draw the package menu again, its header too, and keep its marks and the
rows it is narrowed to."
  (let ((marks (romacs-package--marks)))
    (tabulated-list-init-header)
    (romacs-list-keep-narrowing
     (lambda ()
       (tabulated-list-print t)
       (unless (hash-table-empty-p marks) (romacs-package--mark-again marks))))
    (romacs-list-highlight)))

(defun romacs-package--fit ()
  "Draw the package menu again if its window has room for other columns now.
The marks stay, as a draw leaves them out."
  (let ((shown (mapcar #'cadr tabulated-list-format)))
    (romacs-package--fit-columns)
    (unless (equal shown (mapcar #'cadr tabulated-list-format))
      (romacs-package--redraw))))

(defun romacs-package--follow-width ()
  "Choose the package menu's columns again as its window's width changes."
  (setq romacs-list-fit-function #'romacs-package--fit))

(add-hook 'package-menu-mode-hook #'romacs-package--follow-width)

;;;; The menu's icons

;; The icon of a package's state is drawn over a blank before its name, as in
;; Dired: the name, its button and what a copied row says are text alone.

(defun romacs-package--padding ()
  "The columns before a package's name: its mark's two, then its icon's two."
  (if (romacs-icons-p 'list) 4 2))

(defun romacs-package--show-icons (start end)
  "Draw the icon of each package whose row is between START and END.
Say which rows those are, whole ones, so that none is done for each part."
  (save-excursion
    (let ((start (progn (goto-char start) (pos-bol))) (end (progn (goto-char end) (if (bolp) end (pos-bol 2)))))
      (when (and (romacs-icons-p 'list) (= tabulated-list-padding 4))
        (goto-char start)
        (while (< (point) end)
          (when-let* ((entry (tabulated-list-get-entry))
                      (icon (romacs-icons-for-role (intern-soft (concat "package-" (aref entry 2))))))
            (add-text-properties (+ (point) 2) (+ (point) 3) (list 'display icon 'romacs-package-icon t)))
          (forward-line 1)))
      `(jit-lock-bounds ,start . ,end))))

(defun romacs-package--without-icons (text)
  "TEXT, copied from the package menu, without the icons drawn in it."
  (let ((at 0) (end (length text)))
    (while (setq at (text-property-any at end 'romacs-package-icon t text))
      (remove-list-of-text-properties at (1+ at) '(display romacs-package-icon) text))
    text))

(defun romacs-package--follow-icons ()
  "Draw this package menu's icons as its rows show, and in no copy of them."
  (jit-lock-register #'romacs-package--show-icons)
  (add-function :filter-return (local 'filter-buffer-substring-function) #'romacs-package--without-icons))

(defun romacs-package--icons-changed ()
  "Draw every package menu again, with icons or without as they are wanted now."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'package-menu-mode)
        (setq tabulated-list-padding (romacs-package--padding))
        (romacs-package--fit-columns)
        (romacs-package--redraw)))))

(add-hook 'package-menu-mode-hook #'romacs-package--follow-icons)
(add-hook 'romacs-icons-refresh-hook #'romacs-package--icons-changed)
(advice-add 'package-menu--display :before #'romacs-package--size-menu)

(dolist (command '(package-install package-upgrade package-upgrade-all package-vc-install
                   package-menu--perform-transaction))
  (advice-add command :around (apply-partially #'romacs-package--dispatch command)))

(advice-add 'package--archives-initialize :around #'romacs-package--archives-initialize)
(advice-add 'package--compile :override #'ignore)
(advice-add 'package--save-selected-packages :override #'romacs-package--save-selected)
(advice-add 'package--user-selected-p :around #'romacs-package--user-selected-p)
(romacs-package--read-selected)

(provide 'romacs-package)
;;; romacs-package.el ends here
