;;; autorevert-notify-tests.el --- Auto-Revert polls only the buffers no notification covers  -*- lexical-binding: t -*-

;; With `auto-revert-avoid-polling' t, a buffer whose file notifies its
;; changes is left out of the periodic scan, and one whose file cannot be
;; watched (here in a directory `auto-revert-notify-exclude-dir-regexp'
;; matches, as on a network file system) is still polled.  The global
;; mode decides on its timer after its first scan: before it, no buffer
;; is tracked, and the unwatched one would never be polled.

(require 'ert)
(require 'autorevert)
(require 'filenotify)
(require 'cl-lib)

(defun autorevert-notify-tests--visit (directory)
  "Visit a new file in the new DIRECTORY, and return its buffer."
  (make-directory directory t)
  (let ((file (expand-file-name "file" directory)))
    (write-region "text\n" nil file nil 'silent)
    (find-file-noselect file)))

(defun autorevert-notify-tests--call (function)
  "Call FUNCTION with a buffer whose file notifies and one whose file cannot.
Polling is avoided where notification is available; the second
file's directory is excluded from notification."
  (let* ((root (file-name-as-directory (make-temp-file "autorevert-notify" t)))
         (auto-revert-avoid-polling t)
         (auto-revert-use-notify t)
         (auto-revert-notify-exclude-dir-regexp (regexp-quote (concat root "unwatched/")))
         (notified (autorevert-notify-tests--visit (concat root "watched/")))
         (polled (autorevert-notify-tests--visit (concat root "unwatched/"))))
    (unwind-protect (funcall function notified polled)
      (dolist (buffer (list notified polled))
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (delete-directory root t))))

(defun autorevert-notify-tests--watched-p (buffer)
  "Whether BUFFER's file has a notification watch."
  (and (buffer-local-value 'auto-revert-notify-watch-descriptor buffer) t))

(ert-deftest autorevert-notify-tests-mode-polls-only-unwatched ()
  "Of two buffers in `auto-revert-mode', only the unwatched one is polled."
  (skip-unless file-notify--library)
  (autorevert-notify-tests--call
   (lambda (notified polled)
     (unwind-protect
         (progn
           (dolist (buffer (list notified polled))
             (with-current-buffer buffer (auto-revert-mode 1)))
           (should (equal (mapcar #'autorevert-notify-tests--watched-p (list notified polled))
                          '(t nil)))
           (should (memq polled (auto-revert--polled-buffers)))
           (should-not (memq notified (auto-revert--polled-buffers)))
           (should (timerp auto-revert-timer))
           ;; Only the watched buffer left: nothing is polled.
           (with-current-buffer polled (auto-revert-mode -1))
           (should-not (auto-revert--need-polling-p))
           (should-not auto-revert-timer))
       (dolist (buffer (list notified polled))
         (when (buffer-live-p buffer)
           (with-current-buffer buffer (auto-revert-mode -1))))))))

(ert-deftest autorevert-notify-tests-global-mode-polls-only-unwatched ()
  "Under `global-auto-revert-mode', a scan watches what it can and keeps
polling only the buffer it cannot watch."
  (skip-unless file-notify--library)
  (autorevert-notify-tests--call
   (lambda (notified polled)
     (unwind-protect
         (progn
           (global-auto-revert-mode 1)
           (auto-revert-buffers)
           (should (equal (mapcar #'autorevert-notify-tests--watched-p (list notified polled))
                          '(t nil)))
           (should (memq polled (auto-revert--polled-buffers)))
           (should-not (memq notified (auto-revert--polled-buffers)))
           (should (auto-revert--need-polling-p))
           (should (timerp auto-revert-timer))
           ;; Only the watched buffer left: the next scan stops the timer.
           (kill-buffer polled)
           (auto-revert-buffers)
           (should-not (auto-revert--need-polling-p))
           (should-not auto-revert-timer))
       (global-auto-revert-mode -1)))))

(defun autorevert-notify-tests--drain ()
  "Drain queued file-notification events in batch mode, and what they queued."
  (if (fboundp 'romacs--file-notify-dispatch)
      (romacs--file-notify-dispatch)
    (while (read-event nil nil 0.05)))
  (let ((deadline (+ (float-time) 5)))
    (while (and (or auto-revert--queue-timer auto-revert-remaining-buffers) (< (float-time) deadline))
      (sleep-for 0.01))))

(defmacro autorevert-notify-tests--with-files (count &rest body)
  "BODY with `buffers' visiting COUNT new files, watched and never polled in time.
`reverted' lists the buffers reverted; `typing' non-nil is pending input."
  (declare (indent 1) (debug t))
  `(let* ((root (make-temp-file "autorevert-burst" t))
          (auto-revert-verbose nil) (auto-revert-use-notify t) (auto-revert-interval 300)
          (buffers (mapcar (lambda (i)
                             (let ((file (expand-file-name (format "f%02d.txt" i) root)))
                               (write-region "old\n" nil file nil 'silent)
                               (find-file-noselect file)))
                           (number-sequence 1 ,count)))
          (reverted nil) (typing nil)
          (count (lambda (&rest _) (push (current-buffer) reverted)))
          (input (lambda (&rest _) typing)))
     (unwind-protect
         (progn
           (dolist (buffer buffers) (with-current-buffer buffer (auto-revert-mode 1)))
           (sleep-for 0.1)
           (autorevert-notify-tests--drain)
           (advice-add 'revert-buffer :before count)
           (advice-add 'input-pending-p :override input)
           ,@body)
       (advice-remove 'input-pending-p input)
       (advice-remove 'revert-buffer count)
       (dolist (buffer buffers)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer (set-buffer-modified-p nil) (auto-revert-mode -1))
           (kill-buffer buffer)))
       (delete-directory root t))))

(defun autorevert-notify-tests--write (buffers text)
  "Have one other program write TEXT to the files of BUFFERS in place."
  (should (zerop (apply #'call-process "sh" nil nil nil
                        "-c" "text=$1; shift; for file; do printf %s \"$text\" > \"$file\"; done" "sh"
                        text (mapcar #'buffer-file-name buffers)))))

(defun autorevert-notify-tests--texts (buffers)
  "The distinct texts of BUFFERS."
  (seq-uniq (mapcar (lambda (buffer) (with-current-buffer buffer (buffer-string))) buffers)))

;; The watcher asks these tables in Rust, which cannot run such a test.
(ert-deftest autorevert-notify-tests-a-users-table-loses-no-change ()
  "A change is reported though only Lisp can look its watch up."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-notify-dispatch)))
  (autorevert-notify-tests--with-files 1
    (define-hash-table-test 'autorevert-notify-tests-number (lambda (a b) (= a (+ b 0))) #'identity)
    (let* ((copy (lambda (from)
                   (let ((to (make-hash-table :test 'autorevert-notify-tests-number)))
                     (maphash (lambda (key value) (puthash key value to)) from)
                     to)))
           (file-notify-descriptors (funcall copy file-notify-descriptors))
           (auto-revert--buffer-by-watch-descriptor (funcall copy auto-revert--buffer-by-watch-descriptor)))
      (autorevert-notify-tests--write buffers "new\n")
      (sleep-for 0.2)
      (autorevert-notify-tests--drain)
      (should (equal (autorevert-notify-tests--texts buffers) '("new\n"))))))

(ert-deftest autorevert-notify-tests-burst-stops-on-input ()
  "Notified buffers are reverted by the loop that stops on input, none lost."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-notify-dispatch)))
  (autorevert-notify-tests--with-files 10
    (with-current-buffer (cadr buffers) (insert "mine\n"))
    (setq typing t)
    (autorevert-notify-tests--write buffers "new\n")
    (sleep-for 0.2)
    (romacs--file-notify-dispatch)
    (sleep-for 0.3)
    (should-not reverted)
    (should (equal (autorevert-notify-tests--texts buffers) '("old\n" "mine\nold\n")))
    ;; One goes, one has an edit: neither holds up the others.
    (kill-buffer (pop buffers))
    (let ((edited (pop buffers)))
      (setq typing nil)
      (autorevert-notify-tests--drain)
      (should (equal (autorevert-notify-tests--texts buffers) '("new\n")))
      (should (= (length reverted) 8))
      (should-not auto-revert--queue-timer)
      ;; The edited one waits in the poll set until its edit is undone.
      (should (equal (auto-revert--polled-buffers) (list edited)))
      (should (timerp auto-revert-timer))
      (with-current-buffer edited (set-buffer-modified-p nil))
      (auto-revert-buffers)
      (should (equal (autorevert-notify-tests--texts (list edited)) '("new\n")))
      (kill-buffer edited))))

(ert-deftest autorevert-notify-tests-queued-buffers-survive-a-mode-change ()
  "A queued buffer is reverted whatever its major mode did meanwhile."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-notify-dispatch)))
  (dolist (global '(nil t))
    (autorevert-notify-tests--with-files 2
      (let ((auto-revert--lockout-interval 0.05) (global-auto-revert-ignore-modes '(emacs-lisp-mode)))
        (when global
          (dolist (buffer buffers) (with-current-buffer buffer (auto-revert-mode -1)))
          (global-auto-revert-mode 1))
        (unwind-protect
            (progn
              (setq typing t)
              (autorevert-notify-tests--write buffers "new\n")
              (sleep-for 0.2)
              (romacs--file-notify-dispatch)
              (with-current-buffer (car buffers) (normal-mode))
              (with-current-buffer (cadr buffers) (emacs-lisp-mode))
              (should (equal (autorevert-notify-tests--texts buffers) '("old\n")))
              (setq typing nil)
              (autorevert-notify-tests--drain)
              (should (equal (autorevert-notify-tests--texts buffers) '("new\n")))
              ;; Later changes too, but for a mode the global mode ignores.
              (sleep-for 0.2)
              (autorevert-notify-tests--write buffers "newer\n")
              (sleep-for 0.2)
              (autorevert-notify-tests--drain)
              (should (equal (autorevert-notify-tests--texts buffers)
                             (if global '("newer\n" "new\n") '("newer\n")))))
          (when global (global-auto-revert-mode -1)))))))

(define-derived-mode autorevert-notify-tests-ignoring-mode text-mode "Ignoring"
  "A mode Global Auto-Revert is to leave alone."
  (setq global-auto-revert-ignore-buffer t))

(define-derived-mode autorevert-notify-tests-stale-mode text-mode "Stale"
  "A mode whose buffers always ask to be reverted."
  (setq-local buffer-stale-function #'always revert-buffer-function #'ignore))

(ert-deftest autorevert-notify-tests-mode-change-checks-eligibility-again ()
  "The global mode drops a buffer a mode change made ineligible, no change lost."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-notify-dispatch)))
  (autorevert-notify-tests--with-files 3
    (let ((auto-revert--lockout-interval 0.05) (global-auto-revert-non-file-buffers nil))
      (dolist (buffer buffers) (with-current-buffer buffer (auto-revert-mode -1)))
      (global-auto-revert-mode 1)
      (unwind-protect
          (pcase-let ((`(,ignoring ,due ,fileless) buffers))
            (with-current-buffer ignoring (autorevert-notify-tests-ignoring-mode))
            (setq typing t)
            (autorevert-notify-tests--write (list ignoring due) "new\n")
            (sleep-for 0.2)
            (romacs--file-notify-dispatch)
            (with-current-buffer due (autorevert-notify-tests-ignoring-mode))
            (with-current-buffer fileless
              (set-visited-file-name nil t)
              (autorevert-notify-tests-stale-mode))
            (setq typing nil)
            (autorevert-notify-tests--drain)
            (auto-revert-buffers)
            ;; Only the change notified before the mode was.
            (should (equal reverted (list due)))
            (should (equal (autorevert-notify-tests--texts (list ignoring due)) '("old\n" "new\n")))
            (sleep-for 0.2)
            (autorevert-notify-tests--write (list ignoring due) "newer\n")
            (sleep-for 0.2)
            (autorevert-notify-tests--drain)
            (auto-revert-buffers)
            (should (equal reverted (list due)))
            (dolist (buffer buffers)
              (should-not (buffer-local-value 'auto-revert--global-mode buffer))
              (should-not (autorevert-notify-tests--watched-p buffer))))
        (global-auto-revert-mode -1)))))

(ert-deftest autorevert-notify-tests-tail-goes-on-after-a-mode-change ()
  "After a major mode change only what the file gained is appended."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-notify-dispatch)))
  (autorevert-notify-tests--with-files 1
    (with-current-buffer (car buffers)
      (auto-revert-tail-mode 1)
      (text-mode)
      (autorevert-notify-tests--write buffers "old\nnew\n")
      (sleep-for 0.2)
      (autorevert-notify-tests--drain)
      (should (equal (buffer-string) "old\nnew\n"))
      (auto-revert-tail-mode -1))))

(ert-deftest autorevert-notify-tests-selected-buffer-waits-for-no-input ()
  "Waiting keys go to the new text of the selected window's buffer."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-notify-dispatch)))
  (autorevert-notify-tests--with-files 3
    (save-window-excursion
      (set-window-buffer (selected-window) (cadr buffers))
      (setq typing t)
      (autorevert-notify-tests--write buffers "new\n")
      (sleep-for 0.2)
      (romacs--file-notify-dispatch)
      (should (equal reverted (list (cadr buffers))))
      (should (equal (autorevert-notify-tests--texts buffers) '("old\n" "new\n")))
      ;; One queued before it was selected goes next, input or not.
      (set-window-buffer (selected-window) (car buffers))
      (sleep-for 0.3)
      (should (equal reverted (list (car buffers) (cadr buffers))))
      (setq typing nil)
      (autorevert-notify-tests--drain)
      (should (= (length reverted) 3))
      (should (equal (autorevert-notify-tests--texts buffers) '("new\n"))))))

(ert-deftest autorevert-notify-tests-flurry-reverts-once-then-at-its-end ()
  "Changes during the lockout are reverted together once it ends."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-notify-dispatch)))
  (autorevert-notify-tests--with-files 1
    (let ((auto-revert--lockout-interval 2.0))
      (dotimes (i 5)
        (autorevert-notify-tests--write buffers (format "%d\n" i))
        (sleep-for 0.05)
        (autorevert-notify-tests--drain))
      (should (= (length reverted) 1))
      (let ((deadline (+ (float-time) 10)))
        (while (and (not (equal (autorevert-notify-tests--texts buffers) '("4\n"))) (< (float-time) deadline))
          (sleep-for 0.05)))
      (should (equal (autorevert-notify-tests--texts buffers) '("4\n")))
      (should (= (length reverted) 2)))))

(ert-deftest autorevert-notify-tests-save-by-rename-500 ()
  "Save-by-rename with 500 watched files in one dir delivers at most 1 event and 0 timers."
  (skip-unless file-notify--library)
  (let* ((root (make-temp-file "autorevert-rn500" t))
         (auto-revert-verbose nil)
         (auto-revert-use-notify t)
         (ev 0)
         (counter (lambda (&rest _) (setq ev (1+ ev))))
         bufs)
    (unwind-protect
        (progn
          (dotimes (i 500)
            (let ((f (expand-file-name (format "f%03d.txt" i) root)))
              (write-region "x\n" nil f nil 'silent)
              (push (find-file-noselect f) bufs)))
          (global-auto-revert-mode 1)
          (sleep-for 0.2)
          (autorevert-notify-tests--drain)
          (advice-add 'file-notify-handle-event :before counter)
          (let* ((buf (car bufs))
                 (f (buffer-file-name buf))
                 (tmp (concat f ".tmp"))
                 (before (copy-sequence timer-list)))
            (write-region "renamed in\n" nil tmp nil 'silent)
            (rename-file tmp f t)
            (sleep-for 0.2)
            (autorevert-notify-tests--drain)
            (let ((added (cl-remove-if
                          (lambda (tm)
                            (or (memq tm before)
                                (eq (timer--function tm) 'undo-auto--boundary-timer)))
                          timer-list)))
              (should (<= ev 1))
              (should (= (length added) 0))
              (should (equal (with-current-buffer buf (buffer-string)) "renamed in\n")))))
      (advice-remove 'file-notify-handle-event counter)
      (global-auto-revert-mode -1)
      (dolist (b bufs) (when (buffer-live-p b) (kill-buffer b)))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-deferred-revert-after-undo ()
  "A modified buffer defers reverting until undo restores it to unmodified."
  (skip-unless file-notify--library)
  (let* ((root (make-temp-file "autorevert-defer" t))
         (file (expand-file-name "doc.txt" root))
         (auto-revert-verbose nil)
         (auto-revert-use-notify t)
         (auto-revert-interval 0.2)
         buf)
    (unwind-protect
        (progn
          (write-region "initial\n" nil file nil 'silent)
          (setq buf (find-file-noselect file))
          (with-current-buffer buf
            (auto-revert-mode 1)
            (should (autorevert-notify-tests--watched-p buf))
            (buffer-enable-undo)
            (undo-boundary)
            (insert "unsaved\n")
            (undo-boundary)
            (should (buffer-modified-p))
            (write-region "on-disk\n" nil file nil 'silent)
            (sleep-for 0.2)
            (autorevert-notify-tests--drain)
            (should (equal (buffer-string) "unsaved\ninitial\n"))
            (undo)
            (should-not (buffer-modified-p))
            (let ((deadline (+ (float-time) 3.0)))
              (while (and (not (equal (buffer-string) "on-disk\n"))
                          (< (float-time) deadline))
                (read-event nil nil 0.05)))
            (should (equal (buffer-string) "on-disk\n"))))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (set-buffer-modified-p nil)
          (auto-revert-mode -1))
        (kill-buffer buf))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-own-save-delivers-zero-events ()
  "Saving a watched buffer from Romacs delivers 0 Lisp file-notify events."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-watch-add)))
  (let* ((root (make-temp-file "autorevert-ownsave" t))
         (file (expand-file-name "own.txt" root))
         (auto-revert-verbose nil)
         (auto-revert-use-notify t)
         (make-backup-files nil)
         (create-lockfiles nil)
         (ev 0)
         (counter (lambda (&rest _) (setq ev (1+ ev))))
         buf)
    (unwind-protect
        (progn
          (write-region "v1\n" nil file nil 'silent)
          (setq buf (find-file-noselect file))
          (with-current-buffer buf
            (auto-revert-mode 1)
            (sleep-for 0.1)
            (autorevert-notify-tests--drain)
            (advice-add 'file-notify-handle-event :before counter)
            (insert "v2\n")
            (save-buffer)
            (sleep-for 0.2)
            (autorevert-notify-tests--drain)
            (should (= ev 0))))
      (advice-remove 'file-notify-handle-event counter)
      (when (buffer-live-p buf)
        (with-current-buffer buf (auto-revert-mode -1))
        (kill-buffer buf))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-dir-move-self-rebinds-and-reverts ()
  "Renaming a watched directory stops its file watches so auto-revert polls and reverts."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-watch-add)))
  (let* ((root (make-temp-file "autorevert-dirmove" t))
         (dir (expand-file-name "sub" root))
         (moved (expand-file-name "sub-old" root))
         (file (expand-file-name "doc.txt" dir))
         (auto-revert-verbose nil)
         (auto-revert-use-notify t)
         (auto-revert-avoid-polling t)
         buf)
    (unwind-protect
        (progn
          (make-directory dir t)
          (write-region "v1\n" nil file nil 'silent)
          (setq buf (find-file-noselect file))
          (with-current-buffer buf
            (auto-revert-mode 1)
            (should (autorevert-notify-tests--watched-p buf))
            (sleep-for 0.1)
            (autorevert-notify-tests--drain)
            ;; Rename directory away, recreate at original path, write new file.
            (rename-file dir moved)
            (make-directory dir t)
            (write-region "v2-replaced\n" nil file nil 'silent)
            (sleep-for 0.2)
            (autorevert-notify-tests--drain)
            (should-not (autorevert-notify-tests--watched-p buf))
            (should (memq buf (auto-revert--polled-buffers)))
            (auto-revert-buffers)
            (should (equal (buffer-string) "v2-replaced\n"))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (auto-revert-mode -1))
        (kill-buffer buf))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-symlinked-parent-polls ()
  "A file visited through a symlinked parent directory falls back to polling."
  (skip-unless file-notify--library)
  (let* ((root (make-temp-file "autorevert-symparent" t))
         (real (expand-file-name "real" root))
         (link (expand-file-name "link" root))
         (real-file (expand-file-name "doc.txt" real))
         (link-file (expand-file-name "doc.txt" link))
         (auto-revert-verbose nil)
         (auto-revert-use-notify t)
         (auto-revert-avoid-polling t)
         (find-file-visit-truename nil)
         buf)
    (unwind-protect
        (progn
          (make-directory real t)
          (make-symbolic-link real link)
          (write-region "v1\n" nil real-file nil 'silent)
          (setq buf (find-file-noselect link-file))
          (with-current-buffer buf
            (auto-revert-mode 1)
            (should-not (autorevert-notify-tests--watched-p buf))
            (should (memq buf (auto-revert--polled-buffers)))
            (write-region "v2\n" nil real-file nil 'silent)
            (auto-revert-buffers)
            (should (equal (buffer-string) "v2\n"))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (auto-revert-mode -1))
        (kill-buffer buf))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-stopped-id-never-removes-replacement-watch ()
  "Native watch IDs are never recycled across worker restarts."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-watch-add)))
  (let* ((root (make-temp-file "autorevert-id" t))
         (f1 (expand-file-name "a.txt" root))
         (f2 (expand-file-name "b.txt" root))
         (fired nil)
         d1 d2)
    (unwind-protect
        (progn
          (write-region "a\n" nil f1 nil 'silent)
          (write-region "b\n" nil f2 nil 'silent)
          (setq d1 (file-notify-add-watch f1 '(change) #'ignore))
          (file-notify-rm-watch d1)
          (setq d2 (file-notify-add-watch f2 '(change) (lambda (ev) (push ev fired))))
          (should-not (eql d1 d2))
          ;; Stale unregister and stale queued event for d1 must not affect d2.
          (file-notify-rm-watch d1)
          (romacs--file-watch-event (list d1 'changed f1))
          (romacs--file-watch-event (list d1 'stopped f1))
          (should (file-notify-valid-p d2))
          (should (null fired)))
      (when d2 (file-notify-rm-watch d2))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-rm-watch-cancels-ordinary-and-settles-before-stop ()
  "Explicit removal cancels undelivered ordinary events and settles state before `stopped'."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-watch-add)))
  (let* ((root (make-temp-file "autorevert-rm" t))
         (file (expand-file-name "a.txt" root))
         (actions nil)
         (valid-in-stop 'unset)
         (entry-in-stop 'unset)
         desc)
    (unwind-protect
        (progn
          (write-region "v1\n" nil file nil 'silent)
          (setq desc
                (file-notify-add-watch
                 file '(change)
                 (lambda (ev)
                   (push (nth 1 ev) actions)
                   (if (eq (nth 1 ev) 'stopped)
                       (progn
                         (setq valid-in-stop (file-notify-valid-p desc)
                               entry-in-stop (gethash desc file-notify-descriptors))
                         (error "simulated dead process on stop"))
                     (error "ordinary callback should have been cancelled")))))
          ;; Queue an ordinary edit both on disk and in special events.
          (write-region "v2\n" nil file nil 'silent)
          (sleep-for 0.15)
          (push `(file-notify (,desc changed ,file) romacs--file-watch-event)
                romacs--special-events)
          (should-error (file-notify-rm-watch desc))
          (autorevert-notify-tests--drain)
          (should (equal actions '(stopped)))
          (should-not valid-in-stop)
          (should-not entry-in-stop)
          (should-not (file-notify-valid-p desc))
          (should-not (gethash desc file-notify-descriptors)))
      (when desc (ignore-errors (file-notify-rm-watch desc)))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-overflow-rescan-refreshes-dired ()
  "A `rescan' overflow delivery refreshes a watched Dired buffer."
  (skip-unless (and file-notify--library (fboundp 'romacs--file-watch-add)))
  (require 'dired)
  (let* ((root (make-temp-file "autorevert-dired-ovf" t))
         (auto-revert-verbose nil)
         (auto-revert-use-notify t)
         (auto-revert-avoid-polling t)
         buf)
    (unwind-protect
        (progn
          (write-region "a\n" nil (expand-file-name "first.txt" root) nil 'silent)
          (setq buf (dired-noselect root))
          (with-current-buffer buf
            (auto-revert-mode 1)
            (should (autorevert-notify-tests--watched-p buf))
            (sleep-for 0.1)
            (autorevert-notify-tests--drain)
            ;; Create a file, discard normal events, then deliver `rescan'.
            (write-region "b\n" nil (expand-file-name "after-overflow.txt" root) nil 'silent)
            (sleep-for 0.15)
            (when (fboundp 'romacs--file-watch-drain)
              (romacs--file-watch-drain))
            (setq romacs--special-events nil)
            (should-not (string-match-p "after-overflow\\.txt" (buffer-string)))
            (let ((desc auto-revert-notify-watch-descriptor))
              (romacs--file-watch-event (list desc 'rescan root)))
            (autorevert-notify-tests--drain)
            (should (string-match-p "after-overflow\\.txt" (buffer-string)))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (auto-revert-mode -1))
        (kill-buffer buf))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-live-image-adoption-clears-watches ()
  "Live-image adoption clears inherited file-notify state and buffer descriptors."
  ;; Adopting drops the watches and auto-save files of every buffer there is.
  (skip-unless (and noninteractive
                    file-notify--library
                    (fboundp 'romacs--file-watch-add)
                    (require 'live-image nil t)))
  (let* ((root (make-temp-file "autorevert-adopt" t))
         (file (expand-file-name "doc.txt" root))
         (other (expand-file-name "other.txt" root))
         (auto-revert-verbose nil)
         (auto-revert-use-notify t)
         buf d-old d-new)
    (unwind-protect
        (progn
          (write-region "v1\n" nil file nil 'silent)
          (write-region "v2\n" nil other nil 'silent)
          (setq buf (find-file-noselect file))
          (with-current-buffer buf
            (auto-revert-mode 1)
            (setq d-old auto-revert-notify-watch-descriptor)
            (should (autorevert-notify-tests--watched-p buf))
            (should (memq #'auto-revert-notify-rm-watch kill-buffer-hook)))
          (let ((timer-list timer-list)
                (timer-idle-list timer-idle-list)
                (kill-emacs-hook kill-emacs-hook)
                (romacs--special-events
                 (list '(file-notify (999 changed "/tmp/stale") romacs--file-watch-event)
                       '(other-event keep-me)))
                (romacs--isolate-zygotes (make-hash-table))
                (romacs--isolate-zygote-images (make-hash-table)))
            (romacs--live-image-adopted)
            (should (= (hash-table-count file-notify-descriptors) 0))
            (should (= (hash-table-count auto-revert--buffer-by-watch-descriptor) 0))
            (should (equal romacs--special-events '((other-event keep-me))))
            (with-current-buffer buf
              (should-not auto-revert-notify-watch-descriptor)
              (should-not (memq #'auto-revert-notify-rm-watch kill-buffer-hook))))
          ;; Killing the inherited buffer must not disturb a new watch added later.
          (setq d-new (file-notify-add-watch other '(change) #'ignore))
          (kill-buffer buf)
          (setq buf nil)
          (should (file-notify-valid-p d-new)))
      (when d-old (romacs--file-watch-rm d-old))
      (when d-new (file-notify-rm-watch d-new))
      (when (buffer-live-p buf)
        (with-current-buffer buf (auto-revert-mode -1))
        (kill-buffer buf))
      (delete-directory root t))))

(ert-deftest autorevert-notify-tests-live-image-adoption-forgets-the-session ()
  "A worker of a live image keeps nothing its libraries held for the session."
  ;; Adopting drops the watches and auto-save files of every buffer there is.
  (skip-unless noninteractive)
  (require 'romacs-agent-service)
  (let ((timer-list nil) (timer-idle-list nil) (kill-emacs-hook nil) (romacs--special-events nil)
        (romacs--isolate-zygotes (make-hash-table))
        (romacs--isolate-zygote-images (make-hash-table))
        (held '(romacs--isolates romacs--isolate-inbox romacs--isolate-waiting romacs--isolate-deferred
                romacs--isolate-forks romacs--inotify-watch-list file-notify--pending-rename
                auto-revert--polled auto-revert--queue-timer auto-revert-remaining-buffers
                romacs-agent-service--listeners romacs-agent-service--peers)))
    (puthash 'live t romacs--isolate-zygotes)
    (puthash 'live 1 romacs--isolate-zygote-images)
    (cl-progv held (make-list (length held) '(session))
      (romacs--live-image-adopted)
      (should-not (seq-filter #'symbol-value held))
      (should (= 0 (hash-table-count romacs--isolate-zygotes)))
      (should (= 0 (hash-table-count romacs--isolate-zygote-images))))))

;;; autorevert-notify-tests.el ends here
