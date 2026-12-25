;;; romacs-term-keep.el --- Terminals that outlive the session  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Keeps terminal helper processes in `romacs-keeper' so terminals survive
;; session restarts and crashes.  Owns all keeper interactions for terminals;
;; `romacs-term.el' stays independent via `romacs-term-open-function' and
;; `romacs-term-close-hook'.

;;; Code:

(require 'romacs-keeper)
(require 'seq)
(require 'warm-restart-paths)

(defvar romacs-term-session)
(defvar romacs-term-open-function)
(defvar romacs-term-close-hook)
(defvar romacs-term-attach-failed-functions)
(defvar romacs-term-resume-command)
(defvar romacs-term-resume-directory)
(declare-function romacs-term--prepare "romacs-term" (directory))
(declare-function romacs-term--bound "romacs-term" ())
(declare-function romacs--term-create "terminal.rs" (shell directory &optional columns rows))
(declare-function romacs--term-adopt "terminal.rs" (handle &optional columns rows))
(declare-function romacs--term-close "terminal.rs" (session))
(declare-function romacs--term-helper-version "terminal.rs" (session))

(defvar desktop-save-buffer)
(defvar desktop-buffer-mode-handlers)
(defvar warm-restart-passive)
(defvar warm-restart-activate-functions)
(defvar warm-restart-blocker-functions)
(declare-function romacs-restart-successor-command "warm-restart-launch" ())
(declare-function romacs-checkpoint-restart-under-way-p "romacs-checkpoint" ())

(defvar-local romacs-term-handle nil
  "Keeper handle of this buffer's terminal helper process, or nil.")

(defvar-local romacs-term-keep--spawned nil
  "Non-nil when this buffer spawned its keeper handle rather than reattaching.")

(defun romacs-term-keep--hold (handle &optional spawned)
  "Make HANDLE the current buffer's, to be reattached after a restart.
SPAWNED non-nil says this buffer spawned it.  With nil HANDLE the buffer
holds none."
  (setq romacs-term-handle handle
        romacs-term-keep--spawned (and handle spawned))
  (setq-local desktop-save-buffer (and handle #'romacs-term--desktop-save)))

(defvar romacs-term-keep--watch nil
  "Timer polling keeper status while kept terminals are open.")

(defvar romacs-term-keep--dead nil
  "Handles of terminals whose helper has ended, awaiting keeper close.")

(defvar romacs-term-keep--protected nil
  "Temporarily protected unkept handles as (INCARNATION . HANDLE) pairs.")

(defun romacs-term-keep--protect-key (handle)
  "Return the protection key (INCARNATION . HANDLE) for the attached keeper."
  (cons (plist-get romacs-keeper-attachment :incarnation) handle))

(defun romacs-term--keeper ()
  "Return non-nil when `romacs-keeper' is enabled and attached."
  (and romacs-keeper-enabled
       (or (romacs-keeper-attached-p) (romacs-keeper-attach))))

(defun romacs-term--say-error (text)
  "Display TEXT in the echo area using the `error' face."
  (message "%s" (propertize text 'face 'error)))

(defun romacs-term-keep--any-handles-p ()
  "Return non-nil if any live buffer holds a keeper handle or dead handles remain."
  (or romacs-term-keep--dead
      (let ((buffers (buffer-list)) (found nil))
        (while (and buffers (not found))
          (when (buffer-local-value 'romacs-term-handle (car buffers))
            (setq found t))
          (setq buffers (cdr buffers)))
        found)))

(defun romacs-term-keep--ensure-watch ()
  "Start the dead-helper watch timer if not already running."
  (unless romacs-term-keep--watch
    (setq romacs-term-keep--watch (run-with-timer 1 1 #'romacs-term-keep--release-dead))))

(defun romacs-term-keep--maybe-stop-watch ()
  "Cancel the watch timer when no kept terminals remain."
  (when (and romacs-term-keep--watch (not (romacs-term-keep--any-handles-p)))
    (cancel-timer romacs-term-keep--watch)
    (setq romacs-term-keep--watch nil)))

(defun romacs-term-keep--on-close ()
  "Release this buffer's keeper handle when its terminal closes."
  (when romacs-term-handle
    (ignore-errors (romacs-keeper-close romacs-term-handle))
    (romacs-term-keep--hold nil))
  (romacs-term-keep--maybe-stop-watch))

(defun romacs-term-keep--row (handle)
  "Return the attached keeper's row for HANDLE, or nil."
  (seq-find (lambda (row) (eql (plist-get row :handle) handle)) (romacs-keeper-handles)))

(defun romacs-term-keep--dead-p (row)
  "Return non-nil when the helper in the keeper's ROW has ended.
One stopped, or continued since, still runs its shell."
  (memq (car (plist-get row :status)) '(exited signaled)))

(defun romacs-term-keep--drain-events ()
  "Record handles of terminal helpers reported exited or signaled by keeper."
  (dolist (event (ignore-errors (romacs-keeper-events)))
    (let ((row (cdr event)))
      (when (and (eq (car event) 'status)
                 (equal (plist-get row :kind) "terminal")
                 (romacs-term-keep--dead-p row))
        (dolist (buffer (buffer-list))
          (when (eql (buffer-local-value 'romacs-term-handle buffer) (plist-get row :handle))
            (with-current-buffer buffer (romacs-term-keep--hold nil))))
        (push (plist-get row :handle) romacs-term-keep--dead)))))

(defun romacs-term-keep--release-dead ()
  "Close keeper handles for helpers that have ended and stop timer if idle."
  (when (romacs-keeper-attached-p)
    (romacs-term-keep--drain-events)
    (when romacs-term-keep--dead
      (let ((listed (condition-case nil
                        (cons t (mapcar (lambda (row) (plist-get row :handle)) (romacs-keeper-handles)))
                      (error nil))))
        (when listed
          (dolist (handle romacs-term-keep--dead)
            (when (or (not (memq handle (cdr listed)))
                      (ignore-errors (romacs-keeper-close handle) t))
              (setq romacs-term-keep--dead (delq handle romacs-term-keep--dead))))))))
  (romacs-term-keep--maybe-stop-watch))

(defconst romacs-term-keep-protocol-version 4
  "Protocol version of terminal helpers spawned and reattached by this build.")

(defun romacs-term-keep--ensure-release-support ()
  "Return non-nil when the attached keeper supports releasing claims (v2+).
Attempts an in-place keeper upgrade when attached to an older keeper."
  (let ((ver (or (romacs-keeper-protocol-version) 0)))
    (when (< ver 2)
      (ignore-errors (romacs-keeper-upgrade))
      (setq ver (or (romacs-keeper-protocol-version) 0)))
    (>= ver 2)))

(defun romacs-term-keep--on-attach-failed (error-message)
  "Clean up keeper state in the current buffer after a failed async handshake.
The buffer lets go of its handle even when the keeper refuses: killing it
must not close a shell that still runs."
  (let ((handle romacs-term-handle)
        (spawned romacs-term-keep--spawned)
        (cleanup-err nil))
    (when handle
      (romacs-term-keep--hold nil)
      (condition-case err
          (if spawned (romacs-keeper-close handle) (romacs-keeper-release handle))
        (error
         (setq cleanup-err (error-message-string err))
         (unless spawned
           (when-let* ((row (ignore-errors (romacs-term-keep--row handle))))
             (romacs-term-keep--protect row))))))
    (when romacs-term-session
      (ignore-errors (romacs--term-close romacs-term-session))
      (setq romacs-term-session nil))
    (romacs-term-keep--maybe-stop-watch)
    (romacs-term--ended
     (if cleanup-err
         (format "%s (keeper cleanup failed: %s)" error-message cleanup-err)
       error-message)
     'error)))

;;;###autoload
(defun romacs-term-keep-open (shell directory)
  "Start SHELL in DIRECTORY as a keeper-owned terminal, returning its session."
  (if (not (romacs-term--keeper))
      (romacs--term-create shell directory)
    (romacs-term-keep--ensure-release-support)
    (let* ((host (expand-file-name invocation-name invocation-directory))
           (row (romacs-keeper-spawn "terminal" romacs-term-keep-protocol-version
                                     (list host "--terminal-helper" shell)
                                     :environment process-environment
                                     :directory (directory-file-name (expand-file-name directory))
                                     :descriptors '((0 . null) (1 . null) (2 . null) (3 . socket) (4 . pty))
                                     :metadata (encode-coding-string (buffer-name) 'utf-8)))
           (handle (plist-get row :handle))
           (bound nil))
      (unwind-protect
          (prog1 (romacs--term-adopt handle)
            (romacs-term-keep--hold handle t)
            (setq bound t)
            (romacs-term-keep--ensure-watch))
        (unless bound (ignore-errors (romacs-keeper-close handle)))))))

(defun romacs-term--desktop-save (_dirname)
  "Return desktop metadata needed to reattach this terminal after restart.
It keeps the program's resume command (OSC 7577) to offer, never to run."
  (and romacs-term-handle
       (let ((window (get-buffer-window (current-buffer) t)))
         (list :handle romacs-term-handle
               :incarnation (plist-get romacs-keeper-attachment :incarnation)
               :session (emacs-pid)
               :directory default-directory
               :columns (if window (window-body-width window) 80)
               :rows (if window (window-body-height window) 24)
               :resume-command (and (boundp 'romacs-term-resume-command) romacs-term-resume-command)
               :resume-directory (and (boundp 'romacs-term-resume-directory) romacs-term-resume-directory)))))

(defun romacs-term--ended (why &optional face)
  "Display WHY in the current terminal buffer when reattachment failed."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (propertize (format "This terminal did not come back: %s.\n" why) 'face (or face 'warning)))
    (set-buffer-modified-p nil)))

(defvar romacs-term-reattach-seconds nil
  "Reattach timings, newest first: (BUFFER . SECONDS).")

(defun romacs-term--reattach (misc)
  "Attach the current buffer to the kept terminal described by MISC."
  (unless romacs-term-session
    (let ((started (float-time)))
      (romacs-term--reattach-1 misc)
      (push (cons (buffer-name) (- (float-time) started)) romacs-term-reattach-seconds))))

(defun romacs-term-keep--verdict (row same-keeper unreachable)
  "Decide what becomes of a kept terminal from the keeper's ROW for it.
SAME-KEEPER is nil when the attached keeper is not the one that held it,
and UNREACHABLE says why no keeper could be asked, or is nil.  Return
\(ACTION . WHY): `adopt' it, `close' its handle, `forget' it where it is,
or tell the user the keeper is `unreachable'."
  (let ((version (plist-get row :version)))
    (cond
     (unreachable (cons 'unreachable unreachable))
     ((not same-keeper) '(forget . "the keeper that held it is gone"))
     ((not row) '(forget . "its keeper no longer holds it"))
     ((romacs-term-keep--dead-p row)
      (cons 'close (format "its helper process ended (%s)"
                           (mapconcat (lambda (part) (format "%s" part)) (plist-get row :status) " "))))
     ((not (eql version romacs-term-keep-protocol-version))
      (cons 'forget (format "its helper speaks protocol version %s (this build requires %d)"
                            version romacs-term-keep-protocol-version)))
     (t '(adopt)))))

(defun romacs-term-keep--protect (row)
  "Keep ROW's handle, which cannot be claimed yet, from the sweep of orphans."
  (let* ((handle (plist-get row :handle))
         (key (romacs-term-keep--protect-key handle)))
    (when (and (not (plist-get row :kept))
               (ignore-errors (romacs-keeper-set-kept handle t) t)
               (not (member key romacs-term-keep--protected)))
      (push key romacs-term-keep--protected))))

(defun romacs-term--reattach-1 (misc)
  "Perform keeper lookup and adoption for MISC in an unbound buffer."
  (let* ((handle (plist-get misc :handle))
         (unreachable nil)
         (same-keeper (and (condition-case err (romacs-term--keeper)
                             (romacs-keeper-error (setq unreachable (error-message-string err)) nil))
                           (equal (plist-get romacs-keeper-attachment :incarnation) (plist-get misc :incarnation))))
         (row (and same-keeper (romacs-term-keep--row handle))))
    (pcase-let ((`(,action . ,why) (romacs-term-keep--verdict row same-keeper unreachable)))
      (cond
       ((not (eq action 'adopt))
        (when (eq action 'close) (ignore-errors (romacs-keeper-close handle)))
        (romacs-term--ended why (and (eq action 'unreachable) 'error))
        (when (eq action 'unreachable)
          (romacs-term--say-error (format "Terminal %s did not come back: %s" (buffer-name) why))))
       ((romacs-term-keep--ensure-release-support) (romacs-term--claim-and-adopt handle misc))
       (t
        (romacs-term-keep--protect row)
        (romacs-term--ended
         (format "its keeper speaks protocol version %s and cannot release failed claims; upgrade keeper first"
                 (or (romacs-keeper-protocol-version) 0))))))))

(defun romacs-term--claim-and-adopt (handle misc)
  "Claim keeper HANDLE using MISC and bind the current buffer to its terminal."
  (romacs-keeper-claim handle (plist-get misc :session))
  (let ((bound nil)
        (key (romacs-term-keep--protect-key handle)))
    (unwind-protect
        (progn
          (setq romacs-term-session
                (condition-case nil (romacs--term-adopt handle)
                  (error (romacs--term-adopt handle (plist-get misc :columns) (plist-get misc :rows)))))
          (romacs-term-keep--hold handle)
          (setq bound t)
          (when (and (member key romacs-term-keep--protected)
                     (ignore-errors (romacs-keeper-set-kept handle nil) t))
            (setq romacs-term-keep--protected (delete key romacs-term-keep--protected)))
          (romacs-term-keep--ensure-watch)
          (romacs-term--bound))
      (unless bound
        (ignore-errors (romacs-keeper-release handle))))))

(defvar romacs-term--successor-versions nil
  "Cached successor build helper protocol versions: (PROGRAM MODIFIED LOW . HIGH).")

(defun romacs-term--successor-versions ()
  "Return the helper version range (LOW . HIGH) supported by the restart target.
A terminal's own directory may be a remote host's: the program is not."
  (let ((program (with-current-buffer (window-buffer (selected-window))
                   (caar (romacs-restart-successor-command)))))
    (warm-restart-locally (romacs-term--program-versions program))))

(defun romacs-term--program-versions (program)
  "The helper version range PROGRAM reads, kept until it is another file."
  (let ((modified (file-attribute-modification-time (file-attributes program))))
    (unless (and (equal (car romacs-term--successor-versions) program)
                 (equal (cadr romacs-term--successor-versions) modified))
      (setq romacs-term--successor-versions
            (cons program
                  (cons modified
                        (with-temp-buffer
                          (and (file-executable-p program)
                               (executable-find "timeout")
                               (eql 0 (ignore-errors
                                        (call-process "timeout" nil t nil "--kill-after=1" "2"
                                                      program "--terminal-versions")))
                               (progn (goto-char (point-min))
                                      (looking-at "\\([0-9]+\\) \\([0-9]+\\)$"))
                               (cons (string-to-number (match-string 1))
                                     (string-to-number (match-string 2)))))))))
    (cddr romacs-term--successor-versions)))

;;;###autoload
(defun romacs-term--restart-blocker ()
  "Return a reason if this buffer's helper or keeper version blocks warm restart."
  (when (and romacs-term-handle romacs-term-session)
    (let ((speaks (romacs--term-helper-version romacs-term-session))
          (reads (romacs-term--successor-versions)))
      (cond
       ((and speaks reads (not (<= (car reads) speaks (cdr reads))))
        (format "terminal %s speaks helper version %d, and the build being started reads %d-%d; close it first"
                (buffer-name) speaks (car reads) (cdr reads)))
       ((not (romacs-term-keep--ensure-release-support))
        (format "terminal %s uses keeper protocol version %s without release support; upgrade keeper or close it first"
                (buffer-name) (or (romacs-keeper-protocol-version) 0)))))))

;;;###autoload
(with-eval-after-load 'warm-restart
  (add-hook 'warm-restart-blocker-functions #'romacs-term--restart-blocker))

(defun romacs-term--restore-buffer (name misc)
  "Return NAME's buffer unless it already holds a terminal other than MISC's."
  (with-current-buffer (get-buffer-create name)
    (if (or (not romacs-term-session)
            (and (eql romacs-term-handle (plist-get misc :handle))
                 (equal (plist-get romacs-keeper-attachment :incarnation) (plist-get misc :incarnation))))
        (current-buffer)
      (generate-new-buffer name))))

;;;###autoload
(defun romacs-term-desktop-restore (_file name misc)
  "Restore terminal buffer NAME from desktop metadata MISC.
Its resume command (OSC 7577) waits for `romacs-term-resume'; nothing runs it."
  (let ((buffer (romacs-term--restore-buffer name misc)))
    (with-current-buffer buffer
      (romacs-term--prepare (or (plist-get misc :directory) default-directory))
      (set (make-local-variable 'romacs-term-resume-command) (plist-get misc :resume-command))
      (set (make-local-variable 'romacs-term-resume-directory) (plist-get misc :resume-directory)))
    (let ((attach (lambda ()
                    (when (buffer-live-p buffer)
                      (with-current-buffer buffer (romacs-term--reattach misc))))))
      (if (bound-and-true-p warm-restart-passive)
          (setq warm-restart-activate-functions (append warm-restart-activate-functions (list attach)))
        (funcall attach)))
    buffer))

(defun romacs-term-keep--buffer-name (row)
  "Return the name the terminal in the keeper's ROW had, or a plain one."
  (let ((name (decode-coding-string (or (plist-get row :metadata) "") 'utf-8)))
    (if (string-empty-p name) "*romacs-term*" name)))

(defun romacs-term-keep--adopt-orphan (row)
  "Reattach the terminal in the keeper's ROW in a new buffer, and return that.
It takes over no buffer of the same name: that one may hold another
terminal, or say why one did not come back."
  (with-current-buffer (generate-new-buffer (romacs-term-keep--buffer-name row))
    (condition-case err
        (progn
          (romacs-term--prepare default-directory)
          (romacs-term--reattach (list :handle (plist-get row :handle)
                                       :incarnation (plist-get romacs-keeper-attachment :incarnation)
                                       :columns 80 :rows 24)))
      (error
       (unless romacs-term-session (romacs-term--ended (error-message-string err) 'error))))
    (current-buffer)))

(defun romacs-term-keep--say-adopted (buffers)
  "Tell which of BUFFERS, made for orphans, have their terminal and which not."
  (let ((names (lambda (buffers) (mapconcat #'buffer-name buffers ", ")))
        (lost (seq-remove (lambda (buffer) (buffer-local-value 'romacs-term-session buffer)) buffers)))
    (when-let* ((back (seq-difference buffers lost)))
      (message "Terminals brought back: %s" (funcall names back)))
    (when lost
      (romacs-term--say-error (format "Terminals that did not come back: %s" (funcall names lost))))))

;;;###autoload
(defun romacs-term-adopt-orphans ()
  "Reattach the terminals an earlier session left running in the keeper.
Each gets a buffer of its own, which says why if it did not come back.
Return the buffers."
  (interactive)
  (let ((buffers nil))
    (when (and romacs-keeper-enabled
               (or (romacs-keeper-attached-p) (file-exists-p (romacs-keeper-socket)))
               (romacs-term--keeper))
      (dolist (row (romacs-keeper-handles))
        (when (and (equal (plist-get row :kind) "terminal") (not (plist-get row :owner-alive)))
          (if (romacs-term-keep--dead-p row)
              (ignore-errors (romacs-keeper-close (plist-get row :handle)))
            (push (romacs-term-keep--adopt-orphan row) buffers))))
      (setq buffers (nreverse buffers))
      (romacs-term-keep--say-adopted buffers))
    buffers))

;;;###autoload
(defun romacs-term--adopt-saying-why ()
  "Adopt orphan terminals on cold startup, leaving planned restores to their image."
  (condition-case err
      (progn
        (require 'romacs-checkpoint)
        (unless (romacs-checkpoint-restart-under-way-p)
          (romacs-term-adopt-orphans)))
    (error (romacs-term--say-error (format "Terminals a gone session left are not back: %s"
                                           (error-message-string err))))))

;;;###autoload
(progn
  (defun romacs-term--adopt-at-startup ()
    "Schedule orphan terminal adoption at the end of interactive startup."
    (unless noninteractive
      (run-at-time 0 nil #'romacs-term--adopt-saying-why)))
  (add-hook 'after-init-hook #'romacs-term--adopt-at-startup))

;;;###autoload
(with-eval-after-load 'desktop
  (add-to-list 'desktop-buffer-mode-handlers '(romacs-term-mode . romacs-term-desktop-restore)))

;;;###autoload
(setq romacs-term-open-function #'romacs-term-keep-open)

(with-eval-after-load 'romacs-term
  (add-hook 'romacs-term-close-hook #'romacs-term-keep--on-close)
  (add-hook 'romacs-term-attach-failed-functions #'romacs-term-keep--on-attach-failed))

(provide 'romacs-term-keep)
;;; romacs-term-keep.el ends here
