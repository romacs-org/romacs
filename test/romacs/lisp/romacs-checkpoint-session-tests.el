;;; romacs-checkpoint-session-tests.el --- A session goes on from its image  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; One image per session: after a crash or a reboot the next session goes
;; on from it as after a restart, but for what only a restart hands over.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-checkpoint-test-support)

(defvar romacs-server-name)

(defmacro rcs--start (&rest body)
  "Run BODY as a session starts: its look for images, and what follows it."
  `(let ((warning-minimum-log-level :emergency))
     (romacs-checkpoint-mode 1)
     ,@body
     (romacs-checkpoint--startup-check)
     (rcs--settle)))

(defun rcs--settle ()
  "Let the restore begun in the command loop end, and what follows it."
  (let ((deadline (+ (float-time) 5)))
    (while (and warm-restart--operation (< (float-time) deadline)) (sleep-for 0.01))
    (sleep-for 0.05)))

(defun rcs--forget (&rest names)
  "Lose the buffers NAMES as their session's end does."
  (dolist (name names) (rct--forget (get-buffer name))))

(defun rcs--string (name)
  "The text of buffer NAME, or nil when there is none."
  (when-let* ((buffer (get-buffer name))) (with-current-buffer buffer (buffer-string))))

(defun rcs--holding (text)
  "The names of the test's buffers holding TEXT."
  (cl-loop for buffer in (seq-difference (buffer-list) rct-before)
           unless (string-prefix-p "*" (buffer-name buffer))
           when (with-current-buffer buffer (string-search text (buffer-string))) collect (buffer-name buffer)))

(ert-deftest romacs-checkpoint-session-a-crash-brings-the-workspace-back ()
  (rct--with
    (let* ((warm-restart-directory rct-root) (kill-ring '("this session's")) (warm-restart-last-report nil)
           (saved (rct--file "saved.txt" "one\ntwo\n")) (edited (rct--file "edited.txt" "disk\n")))
      (with-current-buffer (find-file-noselect saved) (goto-char 5))
      (with-current-buffer (find-file-noselect edited) (goto-char (point-max)) (insert "typed\n"))
      (rct--text "rct-notes" "a note")
      (rct--crash)
      (rcs--forget "saved.txt" "edited.txt" "rct-notes")
      (rcs--start)
      (with-current-buffer "saved.txt"
        (should (equal (list buffer-file-name (point) (buffer-modified-p)) (list saved 5 nil))))
      (with-current-buffer "edited.txt"
        (should (equal (list buffer-file-name (buffer-string) (buffer-modified-p)) (list edited "disk\ntyped\n" t))))
      (should (equal (rcs--string "rct-notes") "a note"))
      ;; Its own image now, none other left; what nobody handed over stays.
      (should (equal (rct--directory-files) (list (file-name-nondirectory (rct--own)))))
      (should (equal kill-ring '("this session's"))))))

(ert-deftest romacs-checkpoint-session-a-file-saved-since-is-never-overwritten ()
  ;; After a crash the disk may be newer than the image: beside it, or as
  ;; it is when it already has the text.
  (rct--with
    (let* ((warm-restart-directory rct-root) (theirs (rct--file "theirs.txt" "old\n")) (ours (rct--file "ours.txt" "old\n")))
      (dolist (file (list theirs ours))
        (with-current-buffer (find-file-noselect file) (goto-char (point-max)) (insert "new\n")))
      (rct--crash)
      (rcs--forget "theirs.txt" "ours.txt")
      (sleep-for 0.02)
      (rct--file "theirs.txt" "theirs\n")
      (rct--file "ours.txt" "old\nnew\n")
      (rcs--start)
      (should (equal (rcs--string "theirs.txt (recovered)") "old\nnew\n"))
      (should (equal (rct--bytes theirs) "theirs\n"))
      (with-current-buffer "ours.txt" (should (equal (list (buffer-string) (buffer-modified-p)) '("old\nnew\n" nil))))
      (should-not (get-buffer "ours.txt (recovered)")))))

(ert-deftest romacs-checkpoint-session-a-clean-start-brings-back-unsaved-text-alone ()
  (rct--with
    (let ((warm-restart-directory rct-root) (saved (rct--file "saved.txt" "one\n")))
      (find-file-noselect saved)
      (rct--text "rct-notes" "a note")
      (rct--crash)
      (rcs--forget "saved.txt" "rct-notes")
      (rcs--start (setq romacs-checkpoint--start-with 'clean))
      (should-not (get-buffer "saved.txt"))
      (should (equal (rcs--string "rct-notes") "a note"))
      ;; The only copy went once this session's image held the text.
      (should (equal (rct--directory-files) (list (file-name-nondirectory (rct--own)))))
      (should (member "rct-notes" (rct--names (rct--own)))))))

(ert-deftest romacs-checkpoint-session-a-clean-server-recovers-before-its-record-is-dropped ()
  ;; The look for images may come before `romacs-server-start'.
  (rct--with
    (let ((warm-restart-directory rct-root) (romacs-server-name "daily"))
      (rct--text "rct-notes" "a note")
      (warm-restart--publish-pending (rct--crash) "daily")
      (rcs--forget "rct-notes")
      (rcs--start (setq romacs-checkpoint--start-with 'clean))
      (should (equal (rcs--string "rct-notes") "a note"))
      (should-not (file-exists-p (warm-restart--pending-path "daily"))))))

(ert-deftest romacs-checkpoint-session-a-clean-start-keeps-the-only-copy-it-cannot-hold ()
  (rct--with
    (let ((warm-restart-directory rct-root))
      (rct--text "rct-notes" "a note")
      (rct--crash)
      (rcs--forget "rct-notes")
      (cl-letf (((symbol-function 'warm-restart--write-image) (lambda (&rest _) (error "Disk full"))))
        (rcs--start (setq romacs-checkpoint--start-with 'clean)))
      (should (string-search "a note" (rct--bytes (car (rct--claims))))))))

(ert-deftest romacs-checkpoint-session-another-servers-image-waits-for-it ()
  (rct--with
    (let ((warm-restart-directory rct-root) (saved (rct--file "saved.txt" "one\n")) (romacs-server-name nil) image warned)
      (find-file-noselect saved)
      (rct--text "rct-notes" "a note")
      (let ((meta (symbol-function 'romacs-checkpoint--meta)))
        (cl-letf (((symbol-function 'romacs-checkpoint--meta) (lambda () (plist-put (funcall meta) :server "daily"))))
          (setq image (warm-restart-write nil (rct--dead-image)))))
      (rcs--forget "saved.txt" "rct-notes")
      (cl-letf (((symbol-function 'romacs-checkpoint--file-status) (lambda (file) (and (equal file image) 'dead)))
                ((symbol-function 'display-warning) (lambda (_type message &rest _) (push message warned))))
        ;; A session of no server says what waits there, and leaves it.
        (rcs--start)
        (should (file-exists-p image))
        (should-not (get-buffer "rct-notes"))
        (should (string-search "its own server brings it back" (car warned)))
        ;; That server goes on from it.
        (let ((romacs-server-name "daily")) (rcs--start)))
      (should-not (file-exists-p image))
      (should (get-buffer "saved.txt"))
      (should (equal (rcs--string "rct-notes") "a note")))))

(ert-deftest romacs-checkpoint-session-an-idle-image-holds-no-kills ()
  (rct--with
    (let ((warm-restart-directory rct-root) (kill-ring (list "COPIEDPASSWORD")) (register-alist '((?a . "REGISTERED"))))
      (rct--text "rct-notes" "a note")
      (let ((bytes (rct--bytes (plist-get (romacs-checkpoint-now) :file))))
        (dolist (text '("COPIEDPASSWORD" "REGISTERED")) (should-not (string-search text bytes))))
      ;; A restart hands them over; one that failed takes them back.
      (let ((bytes (rct--bytes (warm-restart-write))))
        (dolist (text '("COPIEDPASSWORD" "REGISTERED")) (should (string-search text bytes))))
      (romacs-checkpoint--take-back)
      (romacs-checkpoint-now)
      (should-not (string-search "COPIEDPASSWORD" (rct--bytes (rct--own)))))))

(ert-deftest romacs-checkpoint-session-live-files-are-named-and-not-loaded ()
  (rct--with
    (let* ((warm-restart-directory rct-root) taken
           (warm-restart-image-part-functions (list (lambda () (cons 'rcs--take-part '(:live "file")))))
           (reader (lambda (data done) (push (cons data (and (bound-and-true-p warm-restart-part-left) 'left)) taken) (funcall done))))
      (rct--text "rct-notes" "a note")
      (rct--crash)
      (should-not (plist-member (rct--form (rct--dead-image)) :parts))
      (rcs--forget "rct-notes")
      (cl-letf (((symbol-function 'rcs--take-part) reader))
        (rcs--start)
        (should (equal taken '(((:live "file") . left))))
        (warm-restart-restore-image (warm-restart-write nil (expand-file-name "handed.image" rct-root))))
      (should (equal (car taken) '((:live "file")))))))

(ert-deftest romacs-checkpoint-session-a-file-asked-for-stays-shown ()
  (rct--with
    (let ((warm-restart-directory rct-root) (asked (rct--file "asked.txt" "one\ntwo\nthree\n")))
      (save-window-excursion
        (switch-to-buffer (rct--text "rct-notes" "a note"))
        (rct--crash)
        (rcs--forget "rct-notes")
        (switch-to-buffer (find-file-noselect asked))
        (goto-char (point-min))
        (forward-line 2)
        (rcs--start)
        (should (looking-at-p "three"))
        (should (get-buffer "rct-notes"))
        (should (equal (buffer-name (window-buffer)) "asked.txt"))
        ;; With none asked for, the window shows what it did.
        (rct--crash)
        (switch-to-buffer "*scratch*")
        (rcs--forget "rct-notes" "asked.txt")
        (setq warm-restart-last-report nil)
        (rcs--start)
        (should (equal (buffer-name (window-buffer)) "asked.txt"))))))

;; A chat's draft changes no buffer's text.
(ert-deftest romacs-checkpoint-session-a-draft-typed-after-the-first-image-comes-back ()
  (rct--with
    (let* ((warm-restart-directory rct-root)
           (desktop-buffer-mode-handlers (cons (cons 'rct-view-mode #'ignore) desktop-buffer-mode-handlers))
           (view (rct--view "rct-typed" nil)))
      (romacs-checkpoint-now)
      (with-current-buffer view (setq rct-typed "typed in a view"))
      (should (eq (plist-get (romacs-checkpoint-now) :status) 'written))
      (rct--crash)
      (rct--forget view)
      (let ((records (plist-get (car (romacs-checkpoint-recover)) :records)))
        (should (equal (rcs--string (cl-some (lambda (r) (plist-get r :into)) records)) "typed in a view"))))))

(ert-deftest romacs-checkpoint-session-two-copies-of-one-text-come-back-once ()
  ;; A session that ended between writing its own image and letting go of
  ;; the one it restored left both, and two sessions start together: each
  ;; claims one.
  (rct--with
    (let ((warm-restart-directory rct-root) older newer)
      (rct--text "rct-notes" "a note")
      (setq newer (rct--crash) older (concat (file-name-directory newer) (format "claiming-%d-1-s.image" rct--dead-pid)))
      (copy-file newer older)
      (set-file-times older (time-subtract nil 60))
      (rcs--forget "rct-notes")
      ;; The other session has the newer one already.
      (should (romacs-checkpoint--claim (romacs-checkpoint--image newer)))
      (let ((result (car (romacs-checkpoint-recover (list older)))))
        (should (plist-get result :ok))
        (should-not (get-buffer "rct-notes"))
        (should-not (file-exists-p older)))
      ;; Text the newer one does not hold is never let go for it.
      (rct--text "rct-notes" "a note, then more")
      (should (= (length (rct--claims)) 1)))))

(ert-deftest romacs-checkpoint-session-an-older-text-of-another-image-stays ()
  (rct--with
    (let ((warm-restart-directory rct-root) (notes (rct--text "rct-notes" "a note")) older)
      (setq older (concat (rct--crash) ".older.image"))
      (rename-file (rct--dead-image) older)
      (with-current-buffer notes (erase-buffer) (insert "another"))
      (rct--crash)
      (set-file-times older (time-subtract nil 60))
      (rcs--forget "rct-notes")
      (should (romacs-checkpoint--claim (romacs-checkpoint--image (rct--dead-image))))
      (romacs-checkpoint-recover (list older))
      (should (equal (rcs--string "rct-notes") "a note")))))

;; An older build's image, its checkpoint directory on another file system.
(ert-deftest romacs-checkpoint-session-an-image-is-claimed-by-a-rename-alone ()
  (skip-unless (and (file-writable-p "/dev/shm/") (not (equal (file-attribute-device-number (file-attributes "/dev/shm/"))
                                                              (file-attribute-device-number (file-attributes temporary-file-directory))))))
  (rct--with
    (let* ((shm (make-temp-file "/dev/shm/romacs-ckpt-" t)) (romacs-checkpoint-directory (expand-file-name "c/" shm))
           (warm-restart-directory rct-root) (image (expand-file-name "s.image" rct-root)))
      (unwind-protect
          (progn
            (rct--text "rct-notes" "a note")
            (warm-restart-write nil image)
            (rcs--forget "rct-notes")
            (let ((read (symbol-function 'warm-restart--read)) read-from)
              (cl-letf (((symbol-function 'warm-restart--read) (lambda (file) (setq read-from file) (funcall read file))))
                (warm-restart-restore-image image))
              (should (equal read-from image)))
            (should (equal (rcs--string "rct-notes") "a note"))
            (should-not (file-exists-p image))
            (should-not (rct--claims)))
        (delete-directory shm t)))))

;; The target of a restart claimed the image, went on from it, and failed:
;; the session rolled back to restores the copy kept for it, and finds what
;; the target left.
(ert-deftest romacs-checkpoint-session-a-rollback-keeps-what-its-target-held ()
  (dolist (typed '(nil "typed in the target"))
    (rct--with
      (let* ((warm-restart-directory rct-root) (kept (expand-file-name "kept/k.image" rct-root)) (notes (rct--text "rct-notes" "a note")))
        (make-directory (file-name-directory kept))
        (warm-restart-write nil kept)
        (when typed (with-current-buffer notes (goto-char (point-max)) (insert typed)))
        (rct--crash)
        (rcs--forget "rct-notes")
        (setq romacs-checkpoint--start-with 'restore)
        (romacs-checkpoint-mode 1)
        (warm-restart-restore-image kept t)
        (rcs--settle)
        (should (equal (sort (rcs--holding "a note") #'string<)
                       (if typed '("rct-notes" "rct-notes (recovered)") '("rct-notes"))))
        (when typed (should (equal (rcs--holding typed) '("rct-notes (recovered)"))))
        (should (equal (rct--directory-files) (list (file-name-nondirectory (rct--own)))))))))

(ert-deftest romacs-checkpoint-session-a-quit-goes-on-to-the-next-image ()
  (rct--with
    (let ((warm-restart-directory rct-root) (read (symbol-function 'warm-restart--read)) (cut nil))
      (rct--text "rct-first" "one")
      (rename-file (rct--crash) (expand-file-name (format "checkpoint-%d-2.image" rct--dead-pid) romacs-checkpoint-directory))
      (rcs--forget "rct-first")
      (rct--text "rct-second" "two")
      (rct--crash)
      (rcs--forget "rct-second")
      (cl-letf (((symbol-function 'warm-restart--read)
                 (lambda (file) (if cut (funcall read file) (setq cut t) (signal 'quit nil)))))
        (let ((results (romacs-checkpoint-recover)))
          (should (equal (mapcar (lambda (r) (and (plist-get r :ok) t)) results) '(nil t)))
          (should (equal (rct--claims) (list (plist-get (car results) :file))))))
      (should (= (length (append (rcs--holding "one") (rcs--holding "two"))) 1)))))

(ert-deftest romacs-checkpoint-session-an-unchanged-buffer-is-captured-once ()
  (rct--with
    (let ((captured nil) (notes (rct--text "rct-notes" "a note")) (other (rct--text "rct-other" "text")))
      (cl-letf* ((capture (symbol-function 'warm-restart--capture))
                 ((symbol-function 'warm-restart--capture)
                  (lambda (entry) (push (plist-get entry :name) captured) (funcall capture entry))))
        (romacs-checkpoint-now)
        (should (member "rct-notes" captured))
        (setq captured nil)
        (with-current-buffer notes (insert "!"))
        (romacs-checkpoint-now)
        (should (equal captured '("rct-notes")))
        ;; Its blob's place is the new image's, though its record is not new.
        (should (equal (sort (rct--names (rct--own)) #'string<) '("rct-notes" "rct-other")))
        (pcase-let ((`(,form . ,blobs) (warm-restart--read (rct--own))))
          (dolist (record (plist-get form :buffers))
            (when (member (plist-get record :name) '("rct-notes" "rct-other"))
              (should (equal (aref blobs (plist-get record :blob)) (rcs--string (plist-get record :name)))))))
        ;; A killed one is let go.
        (rct--forget other)
        (romacs-checkpoint-now)
        (should-not (gethash other romacs-checkpoint--captured))))))

(ert-deftest romacs-checkpoint-session-a-key-ends-an-idle-capture ()
  (rct--with
    (let ((noninteractive nil))
      (rct--text "rct-notes" "a note")
      (cl-letf (((symbol-function 'input-pending-p) #'always))
        (should (eq (plist-get (romacs-checkpoint-now t) :status) 'interrupted)))
      (should-not (rct--directory-files))
      ;; Asked for, or at the end, it goes on.
      (cl-letf (((symbol-function 'input-pending-p) #'always)) (romacs-checkpoint--at-exit))
      (should (member "rct-notes" (rct--names (rct--own)))))))

(provide 'romacs-checkpoint-session-tests)
;;; romacs-checkpoint-session-tests.el ends here
