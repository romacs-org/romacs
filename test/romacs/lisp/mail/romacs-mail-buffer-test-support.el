;;; romacs-mail-buffer-test-support.el --- A process of its own for a mail test  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A mail fixture opens views and drafts, and ends all there are once it is
;; done.  In a session that is in use they could be its user's, so there it
;; refuses before it does a thing.  In batch the process is the test's.
;;
;; So a test that opens a view or a draft, prompts, connects, starts a process
;; or writes a file is all inside one, its own files included.

;;; Code:

(require 'ert)
(require 'message)
(require 'romacs-mail)
(require 'romacs-mail-search)
(require 'romacs-mail-send)
(require 'romacs-mail-show)
(require 'romacs-mail-tree)

(defvar romacs-mail-test-buffers--kept t
  "The buffers from before the fixture that runs, which binds this.
Outside one it is t: no buffer is a test's.")

(defun romacs-mail-test-buffers--ours-p (buffer)
  "Whether BUFFER is a mail view or draft made since the fixture began."
  (and (listp romacs-mail-test-buffers--kept)
       (not (memq buffer romacs-mail-test-buffers--kept))
       (or (string-match-p "\\`\\*\\(?:romacs-mail\\|Mail HTML: \\|Mail: \\|Thread: \\|Message: \\|unsent mail\\)"
                           (buffer-name buffer))
           ;; A thread's view goes by its subject, an answer by whom it is to.
           (provided-mode-derived-p (buffer-local-value 'major-mode buffer)
                                    '(romacs-mail-show-mode romacs-mail-tree-mode romacs-mail-search-mode message-mode)))))

(defun romacs-mail-test-buffers--kill ()
  "Kill the mail views and drafts made since the fixture began, asking nothing."
  (dolist (buffer (buffer-list))
    ;; One can take another with it.
    (when (and (buffer-live-p buffer) (romacs-mail-test-buffers--ours-p buffer))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (let ((kill-buffer-query-functions nil)) (kill-buffer buffer)))))

(defun romacs-mail-test-buffers--call (body)
  "Call BODY as in a session that starts, then end its mail views and drafts.
Only in a process of its own, where no buffer is a user's."
  (unless noninteractive (user-error "Mail tests need their own process: M-x romacs-live-test"))
  (let ((romacs-mail-test-buffers--kept (buffer-list))
        (romacs-mail--autostart-timer nil) (romacs-mail--reconnect-timer nil)
        (romacs-mail--reconnect-delay 0.25) (romacs-mail--was-connected nil)
        (romacs-mail-send--last-failed nil) (undo-auto-current-boundary-timer nil)
        (message-buffer-list nil)) ; Message kills the oldest of these.
    (unwind-protect (funcall body)
      (when undo-auto-current-boundary-timer (cancel-timer undo-auto-current-boundary-timer))
      (romacs-mail-test-buffers--kill))))

(defun romacs-mail-test-buffers--changed-functions (before)
  "The symbols whose function is not as the table BEFORE has it, which then does."
  (let ((changed nil))
    (mapatoms (lambda (symbol)
                (let ((function (symbol-function symbol)))
                  (unless (eq function (gethash symbol before))
                    (push symbol changed)
                    (puthash symbol function before)))))
    changed))

(defun romacs-mail-test-buffers--should-refuse (fixture)
  "Fail unless FIXTURE, called with a body, refuses before it does a thing.
There is no directory for a file, so one would be a `file-missing'.  As it
refuses, no function is another than before and nothing was loaded."
  (let* ((functions (make-hash-table :test #'eq)) (refused nil) (changed nil) (loaded nil)
         (after-load-functions (list (lambda (file) (push file loaded))))
         (noninteractive nil) (temporary-file-directory "/nonexistent/")
         (process-environment (cons "ROMACS_TEST_RUNTIME_ROOT=/nonexistent" process-environment)))
    (romacs-mail-test-buffers--changed-functions functions)
    (should-error
     (handler-bind ((user-error (lambda (_) (setq refused t changed (romacs-mail-test-buffers--changed-functions functions)))))
       (funcall fixture (lambda (&rest _) (ert-fail "The body ran"))))
     :type 'user-error)
    (should refused)
    (should-not changed)
    (should-not loaded)))

(defmacro romacs-mail-test-buffers--excursion (&rest body)
  "Run BODY as `romacs-mail-test-buffers--call' does, then restore the windows."
  (declare (indent 0) (debug t))
  `(romacs-mail-test-buffers--call (lambda () (save-window-excursion ,@body))))

(defmacro romacs-mail-test-buffers--with-drafts (&rest body)
  "Run BODY with a drafts directory `dir', then let its messages go."
  (declare (indent 0) (debug t))
  `(romacs-mail-test-buffers--excursion
     (let* ((dir (make-temp-file "mail-restart-" t))
            (message-auto-save-directory dir)
            (user-mail-address "sender@example.org")
            (kill-buffer-query-functions nil))
       (unwind-protect (progn ,@body)
         (romacs-mail-test-buffers--kill)
         (delete-directory dir t)))))

(provide 'romacs-mail-buffer-test-support)
;;; romacs-mail-buffer-test-support.el ends here
