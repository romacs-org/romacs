;;; romacs-checkpoint-tests.el --- Idle checkpoints of unsaved buffers, and their recovery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-ram-files)
(require 'romacs-checkpoint)
(require 'romacs-checkpoint-test-support)

(defvar romacs-keeper-restarting)
(defvar romacs-server-name)

;;;; Pure decisions

(ert-deftest romacs-checkpoint-tests-decide ()
  (should (eq (romacs-checkpoint--decide nil nil nil) 'skip))
  (should (eq (romacs-checkpoint--decide nil '(("a" 1 nil "a")) t) 'clear))
  (should (eq (romacs-checkpoint--decide nil nil t) 'clear))
  (should (eq (romacs-checkpoint--decide '(("a" 1 nil "a")) '(("a" 1 nil "a")) t) 'skip))
  (should (eq (romacs-checkpoint--decide '(("a" 2 nil "a")) '(("a" 1 nil "a")) t) 'write))
  ;; Its file gone, the same text is written again.
  (should (eq (romacs-checkpoint--decide '(("a" 1 nil "a")) '(("a" 1 nil "a")) nil) 'write)))

(ert-deftest romacs-checkpoint-tests-owner-status ()
  (let ((meta '(:pid 10 :proc-start "500" :boot-id "B" :host "h"))
        (alive '(:alive t :zombie nil :proc-start "500")))
    (should (eq (romacs-checkpoint--owner-status meta 10 "B" "h" alive) 'self))
    (should (eq (romacs-checkpoint--owner-status meta 11 "B" "h" alive) 'live))
    (should (eq (romacs-checkpoint--owner-status meta 11 "B" "h" '(:alive nil)) 'dead))
    (should (eq (romacs-checkpoint--owner-status meta 11 "B" "h" '(:alive t :zombie t :proc-start "500")) 'dead))
    ;; Another process has its pid by now.
    (should (eq (romacs-checkpoint--owner-status meta 11 "B" "h" '(:alive t :proc-start "900")) 'dead))
    (should (eq (romacs-checkpoint--owner-status meta 10 "B" "h" '(:alive t :proc-start "900")) 'dead))
    ;; Written before a reboot.
    (should (eq (romacs-checkpoint--owner-status meta 11 "C" "h" alive) 'dead))
    ;; Another host's, dead or not, is never touched.
    (should (eq (romacs-checkpoint--owner-status meta 11 "C" "other" '(:alive nil)) 'foreign))
    ;; Nothing recorded to tell a reuse: alive is live.
    (should (eq (romacs-checkpoint--owner-status '(:pid 10) 11 "B" "h" '(:alive t :proc-start "1")) 'live))))

(ert-deftest romacs-checkpoint-tests-file-recovery-action ()
  (let ((record '(:modtime (26000 100) :hash "H" :disk-meta (:size 5 :inode 7)))
        (same '(:exists t :modtime (26000 100) :size 5 :inode 7)))
    (should (eq (romacs-checkpoint--file-recovery-action t same record) 'beside))
    (should (eq (romacs-checkpoint--file-recovery-action nil '(:exists nil) record) 'restore-file))
    (should (eq (romacs-checkpoint--file-recovery-action nil same record) 'restore-file))
    ;; The same time, but another size or file: its text decides.
    (should (eq (romacs-checkpoint--file-recovery-action nil '(:exists t :modtime (26000 100) :size 6 :inode 7 :hash "X")
                                                        record)
                'conflict-beside))
    (should (eq (romacs-checkpoint--file-recovery-action nil '(:exists t :modtime (26000 100) :size 5 :inode 8 :hash "H")
                                                        record)
                'already-saved))
    ;; No baseline recorded: never taken as unchanged.
    (should (eq (romacs-checkpoint--file-recovery-action nil (append same '(:hash "X")) '(:modtime (26000 100) :hash "H"))
                'conflict-beside))
    ;; A remote file is never asked.
    (should (eq (romacs-checkpoint--file-recovery-action nil '(:remote t) record) 'conflict-beside))
    (should (eq (romacs-checkpoint--file-recovery-action nil '(:exists t :modtime (26000 200) :hash "H") record)
                'already-saved))
    (should (eq (romacs-checkpoint--file-recovery-action nil '(:exists t :modtime (26000 200) :hash "X") record)
                'conflict-beside))
    ;; No file when checkpointed, one now: its text decides.
    (dolist (none '(0 -1 (0 . 0) (-1 65535) nil))
      (should (eq (romacs-checkpoint--file-recovery-action nil '(:exists t :modtime 0 :hash "X")
                                                          (list :modtime none :hash "H"))
                  'conflict-beside)))))

(ert-deftest romacs-checkpoint-tests-exit-action ()
  (should (eq (romacs-checkpoint--exit-action nil nil) 'clear))
  (should (eq (romacs-checkpoint--exit-action '(e) t) 'clear))
  ;; A signal, a logout, a bare `kill-emacs': the text stays recoverable.
  (should (eq (romacs-checkpoint--exit-action '(e) nil) 'keep)))

(ert-deftest romacs-checkpoint-tests-small-helpers ()
  (should (equal (romacs-checkpoint--bounded-undo '(1 2 3 4) 2) '((1 2) . t)))
  (should (equal (romacs-checkpoint--bounded-undo '(1 2) 2) '((1 2))))
  (should (equal (romacs-checkpoint--bounded-undo t 2) '(t)))
  (should (equal (romacs-checkpoint--bounded-undo '(1 2 3) nil) '((1 2 3))))
  (should (equal (romacs-checkpoint--parse-stat "12 (a) b) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 777 9")
                 '(:state "S" :start "777")))
  (should (equal (romacs-checkpoint--name-owner "checkpoint-42-1234.image") '(:pid 42 :proc-start "1234" :claiming nil)))
  (should (equal (romacs-checkpoint--name-owner "checkpoint-42-t17r5.image") '(:pid 42 :proc-start nil :claiming nil)))
  (should (equal (romacs-checkpoint--name-owner "claiming-7-99-checkpoint-42-1234.image")
                 '(:pid 7 :proc-start "99" :claiming t)))
  (should (equal (romacs-checkpoint--original-name "claiming-7-99-claiming-8-t1r2-checkpoint-42-1234.image")
                 "checkpoint-42-1234.image"))
  (should (equal (romacs-checkpoint--parse-header "ROMACS-SESSION 1\nFORM 3 1 ab12\nBLOB 2 0 cd\n\n(1)xy")
                 '(44 3 t "ab12")))
  (should-not (romacs-checkpoint--parse-header "ROMACS-SESSION 1\nFORM 3 1 ab12\nBLOB 2 0"))
  (should-not (romacs-checkpoint--parse-header "ROMACS-SESSION 2\nFORM 3 1 ab12\n\n(1)"))
  (let ((user (user-uid)))
    (should (romacs-checkpoint--private-attrs-p (file-attributes temporary-file-directory) #o700 user t))
    (dolist (modes '(#o720 #o777 #o701))
      (should-not (romacs-checkpoint--private-attrs-p (file-attributes temporary-file-directory) modes user t)))
    (should-not (romacs-checkpoint--private-attrs-p (file-attributes temporary-file-directory) #o700 user nil))
    (should-not (romacs-checkpoint--private-attrs-p (file-attributes temporary-file-directory) #o700 (1+ user) t))))

;;;; Writing

(ert-deftest romacs-checkpoint-tests-written-when-dirty-skipped-when-not ()
  (rct--with
    (should (equal (romacs-checkpoint-now) '(:status skipped :file nil :buffers 0 :ids nil)))
    (should-not (rct--directory-files))
    (let* ((draft (rct--text "rct-draft" "first"))
           (written (romacs-checkpoint-now))
           (file (plist-get written :file)))
      (should (eq (plist-get written :status) 'written))
      (should (= (file-modes file) #o600))
      (should (= (file-modes romacs-checkpoint-directory) #o700))
      (should (string-match-p (format "\\`checkpoint-%d-[^-.]+\\.image\\'" (emacs-pid)) (file-name-nondirectory file)))
      (let ((form (rct--form file)))
        (should (eql (plist-get form :schema) 1))
        (should (eql (plist-get (plist-get form :checkpoint) :pid) (emacs-pid)))
        (should (equal (plist-get (plist-get form :checkpoint) :host) (system-name)))
        (should (equal (rct--names file) '("rct-draft"))))
      ;; Unchanged: nothing is written.
      (let ((modtime (file-attribute-modification-time (file-attributes file))))
        (should (eq (plist-get (romacs-checkpoint-now) :status) 'skipped))
        (should (time-equal-p modtime (file-attribute-modification-time (file-attributes file)))))
      ;; The same draft still needs a checkpoint if the file disappeared.
      (delete-file file)
      (should (eq (plist-get (romacs-checkpoint-now) :status) 'written))
      (pcase-let ((`(,form . ,blobs) (warm-restart--read file)))
        (should (equal (aref blobs (plist-get (car (plist-get form :buffers)) :blob)) "first")))
      ;; An edit writes it again.
      (with-current-buffer draft (insert " second"))
      (should (eq (plist-get (romacs-checkpoint-now) :status) 'written))
      (should (string-search "first second" (rct--bytes file)))
      ;; Nothing unsaved: it goes.
      (with-current-buffer draft (set-buffer-modified-p nil))
      (should (eq (plist-get (romacs-checkpoint-now) :status) 'cleared))
      (should-not (file-exists-p file))
      (should-not (rct--directory-files)))))

(ert-deftest romacs-checkpoint-tests-a-failed-removal-clears-after-external-deletion ()
  (skip-unless (/= (user-uid) 0))
  (rct--with
    (let* ((draft (rct--text "rct-draft" "typed"))
           (file (plist-get (romacs-checkpoint-now) :file)))
      (with-current-buffer draft (set-buffer-modified-p nil))
      (set-file-modes romacs-checkpoint-directory #o500)
      (unwind-protect
          (should (eq (plist-get (romacs-checkpoint-now) :status) 'failed))
        (set-file-modes romacs-checkpoint-directory #o700))
      (should (equal romacs-checkpoint--file file))
      (should-not romacs-checkpoint--last-signature)
      (should romacs-checkpoint--failure)
      (delete-file file)
      (should (eq (plist-get (romacs-checkpoint-now) :status) 'cleared))
      (should-not (plist-get (romacs-checkpoint-status) :file))
      (should-not romacs-checkpoint--failure))))

(ert-deftest romacs-checkpoint-tests-a-save-a-mode-off-and-an-exit-delete-it ()
  (rct--with
    (romacs-checkpoint-mode 1)
    (should (memq #'romacs-checkpoint--at-exit kill-emacs-hook))
    (let* ((file (rct--file "a.txt" "disk\n"))
           (buffer (find-file-noselect file)))
      (with-current-buffer buffer (goto-char (point-max)) (insert "typed\n"))
      (should (eq (plist-get (romacs-checkpoint-now) :status) 'written))
      (with-current-buffer buffer (save-buffer))
      (should (romacs-checkpoint--collect t))
      (should-not (rct--directory-files))
      ;; Turned off.
      (with-current-buffer buffer (insert "again"))
      (should (plist-get (romacs-checkpoint-now) :file))
      (romacs-checkpoint-mode -1)
      (should-not (rct--directory-files))
      (should-not (memq #'romacs-checkpoint--at-exit kill-emacs-hook))
      ;; An exit nobody confirmed writes the latest text and keeps it.
      (romacs-checkpoint-mode 1)
      (let ((own (plist-get (romacs-checkpoint-now) :file)))
        (with-current-buffer buffer (insert " late"))
        (romacs-checkpoint--at-exit)
        (should (string-search "again late" (rct--bytes own)))
        ;; A planned restart's end decides later (romacs-checkpoint-handover-tests.el).
        (let ((romacs-keeper-restarting t)) (romacs-checkpoint--at-exit))
        (should (file-exists-p own))
        ;; So it does once the user, asked, let the text go; this session's only.
        (should (plist-get (romacs-checkpoint-now) :file))
        (write-region "someone else's" nil (expand-file-name "checkpoint-1-1.image" romacs-checkpoint-directory))
        (rct--exit t)
        (should (equal (rct--directory-files) '("checkpoint-1-1.image")))))))

(defun rct--exit (confirm)
  "Run `save-buffers-kill-emacs', every buffer question answered yes and
CONFIRM the answer to \"Really exit\", `kill-emacs' running only its hook."
  (let ((confirm-kill-emacs (lambda (_prompt) confirm)) (confirm-kill-processes nil)
        (kill-emacs-query-functions nil))
    (cl-letf (((symbol-function 'save-some-buffers) #'ignore)
              ((symbol-function 'yes-or-no-p) #'always)
              ((symbol-function 'kill-emacs) (lambda (&rest _) (run-hooks 'kill-emacs-hook))))
      (save-buffers-kill-emacs))))

(ert-deftest romacs-checkpoint-tests-only-an-exit-the-user-confirmed-lets-the-text-go ()
  (rct--with
    (romacs-checkpoint-mode 1)
    (let ((own (plist-get (progn (rct--text "rct-draft" "typed") (romacs-checkpoint-now)) :file)))
      ;; Declined: nothing ends; a later end nobody confirmed keeps it.
      (rct--exit nil)
      (romacs-checkpoint--at-exit)
      (should (file-exists-p own))
      (should-not romacs-checkpoint--exit-confirmed)
      (rct--exit t)
      (should-not (file-exists-p own))
      (should-not romacs-checkpoint--exit-confirmed)
      ;; Ended through the server, every buffer let go.
      (setq own (plist-get (progn (with-current-buffer "rct-draft" (insert " more")) (romacs-checkpoint-now)) :file))
      (should (file-exists-p own))
      (require 'romacs-server)
      (cl-letf (((symbol-function 'kill-emacs) (lambda (&rest _) (run-hooks 'kill-emacs-hook))))
        (romacs-server--end-confirmed))
      (should-not (file-exists-p own)))))

(ert-deftest romacs-checkpoint-tests-a-fork-never-touches-its-parents-checkpoint ()
  (rct--with
    (rct--text "rct-draft" "text")
    (let ((file (plist-get (romacs-checkpoint-now) :file)))
      ;; The state as a child with another pid inherits it.
      (setq romacs-checkpoint--owner-pid (1+ (emacs-pid)))
      (romacs-checkpoint--clear)
      (should (file-exists-p file))
      (should-not romacs-checkpoint--file))))

(ert-deftest romacs-checkpoint-tests-what-is-left-out-never-reaches-the-disk ()
  (rct--with
    (let* ((runtime (make-temp-file "romacs-ckpt-run-" t))
           (process-environment (cons (concat "XDG_RUNTIME_DIR=" runtime) process-environment)))
      (unwind-protect
          (let ((ram (find-file-noselect (expand-file-name "entry.txt" runtime))))
            (with-current-buffer ram (insert "RAMSECRET"))
            (with-current-buffer (rct--text "rct-left-out" "LEFTOUTSECRET") (setq-local warm-restart-left-out "probe"))
            (with-current-buffer (rct--text "rct-blocked" "BLOCKEDSECRET")
              (add-hook 'warm-restart-blocker-functions (lambda () "busy") nil t))
            (when (require 'romacs-pass nil t)
              (with-current-buffer (generate-new-buffer "rct-pass")
                (romacs-pass-edit-mode)
                (remove-hook 'warm-restart-blocker-functions #'romacs-pass--restart-blocker t)
                (insert "PASSSECRET")))
            (with-current-buffer (rct--text "rct-secret" "visible ")
              (insert (propertize "STARSECRET" 'romacs-secret t)))
            (rct--text " rct-internal" "INTERNALTEXT")
            (with-current-buffer (rct--text "rct-read-only" "READONLYTEXT") (special-mode))
            (rct--text "rct-plain" "plain text")
            (let* ((file (plist-get (romacs-checkpoint-now) :file)) (bytes (rct--bytes file))
                   (lost (mapcar (lambda (e) (plist-get e :buffer)) (plist-get (rct--form file) :lost))))
              (dolist (secret '("RAMSECRET" "LEFTOUTSECRET" "BLOCKEDSECRET" "PASSSECRET" "STARSECRET"
                                "INTERNALTEXT" "READONLYTEXT"))
                (should-not (string-search secret bytes)))
              (should (string-search "plain text" bytes))
              (should (string-search "**********" bytes))
              (should (member "rct-plain" (rct--names file)))
              (should (member "rct-blocked" lost))
              (should (member "entry.txt" lost))
              (should (member "rct-left-out" lost))))
        (delete-directory runtime t)))))

(defun rct--gpg-buffer ()
  "A buffer visiting an encrypted file name, its plaintext typed, part of
it deleted (in the undo list only), then saved as far as the buffer
knows; and an indirect buffer of it, edited."
  (let ((buffer (generate-new-buffer "secret.gpg")))
    (with-current-buffer buffer
      (setq buffer-file-name (expand-file-name "secret.gpg" rct-root))
      (buffer-enable-undo)
      (insert "GPGKEPT GPGDELETED")
      (undo-boundary)
      (delete-region 8 (point-max))
      (undo-boundary)
      (should (cl-some (lambda (e) (and (consp e) (equal (car-safe e) " GPGDELETED"))) buffer-undo-list))
      (set-buffer-modified-p nil))
    (with-current-buffer (make-indirect-buffer buffer "secret-view" t)
      (insert "GPGVIEW"))
    buffer))

(ert-deftest romacs-checkpoint-tests-an-encrypted-files-text-and-undo-stay-off-the-disk ()
  ;; Neither a checkpoint nor a restart image carries a `.gpg' buffer's
  ;; plaintext or undo, modified or saved, nor an indirect buffer's.
  (rct--with
    (rct--text "rct-plain" "plain text")
    (let ((gpg (rct--gpg-buffer)) (image (expand-file-name "restart.image" rct-root)))
      (should (epa-file-name-p (buffer-file-name gpg)))
      (dolist (modified '(nil t))
        (with-current-buffer gpg (set-buffer-modified-p modified))
        (setq romacs-checkpoint--last-signature nil)
        (let ((bytes (rct--bytes (plist-get (romacs-checkpoint-now) :file))))
          (should (string-search "plain text" bytes))
          (dolist (secret '("GPGKEPT" "GPGDELETED" "GPGVIEW")) (should-not (string-search secret bytes))))
        (warm-restart-write nil image)
        (let ((bytes (rct--bytes image)))
          (should (string-search "plain text" bytes))
          (dolist (secret '("GPGKEPT" "GPGDELETED" "GPGVIEW")) (should-not (string-search secret bytes))))
        (should (eq (with-current-buffer gpg (car (warm-restart--classify))) 'dropped))
        (should (eq (with-current-buffer "secret-view" (car (warm-restart--classify))) 'dropped))))))

(ert-deftest romacs-checkpoint-tests-undo-is-kept-to-its-limit ()
  (rct--with
    (let ((romacs-checkpoint-undo-limit 3))
      (with-current-buffer (rct--text "rct-long-undo" "")
        (buffer-enable-undo)
        (dotimes (i 20) (insert (format "line %d\n" i)) (undo-boundary)))
      (let ((record (car (plist-get (rct--form (plist-get (romacs-checkpoint-now) :file)) :buffers))))
        (should (<= (length (plist-get record :undo)) 3))
        (should (plist-get record :undo-cut))
        (should (> (length (buffer-local-value 'buffer-undo-list (get-buffer "rct-long-undo"))) 3))))))

;;;; Recovering

(ert-deftest romacs-checkpoint-tests-file-hooks-cannot-rewrite-carried-edits ()
  (rct--with
    (let* ((file (rct--file "draft.md" "disk\n"))
           (buffer (find-file-noselect file))
           (find-file-hook '(delete-trailing-whitespace)))
      (with-current-buffer buffer
        (buffer-enable-undo)
        (goto-char (point-max))
        (insert "hard break  \nline\n")
        (undo-boundary))
      (rct--crash)
      (rct--forget buffer)
      (should (plist-get (car (romacs-checkpoint-recover)) :ok))
      (with-current-buffer (find-buffer-visiting file)
        (should (equal (buffer-string) "disk\nhard break  \nline\n"))
        (should (buffer-modified-p))
        (undo-only)
        (should (equal (buffer-string) "disk\n"))))))

(ert-deftest romacs-checkpoint-tests-preserve-claim-if-a-later-hook-changes-a-recovered-buffer ()
  (rct--with
    (let ((buffers (mapcar (lambda (name) (find-file-noselect (rct--file name "disk")))
                           '("a.txt" "b.txt"))))
      (dolist (buffer buffers) (with-current-buffer buffer (insert "draft")))
      (rct--crash)
      (mapc #'rct--forget buffers)
      (let* ((first nil)
             (find-file-hook (list (lambda ()
                                     (if first (with-current-buffer first (erase-buffer))
                                       (setq first (current-buffer))))))
             (result (car (romacs-checkpoint-recover))))
        (should (buffer-live-p first))
        (should-not (plist-get result :ok))
        (should (file-exists-p (plist-get result :file)))
        (should (cdr (romacs-checkpoint--summary (list result))))))))

(ert-deftest romacs-checkpoint-tests-verify-text-recovered-beside-a-conflict ()
  (dolist (conflict '(beside conflict-beside))
    (rct--with
      (let ((buffers (mapcar (lambda (name) (find-file-noselect (rct--file name "disk")))
                             '("first.txt" "second.txt"))))
        (dolist (buffer buffers) (with-current-buffer buffer (insert "draft")))
        (let* ((checkpoint (rct--crash))
               (first (car (plist-get (rct--form checkpoint) :buffers)))
               (file (plist-get first :file))
               (name (format "%s (recovered)" (plist-get first :name))))
          (mapc #'rct--forget buffers)
          (if (eq conflict 'beside)
              (with-current-buffer (find-file-noselect file) (insert "other edit"))
            (with-temp-file file (insert "new disk content")))
          (let* ((killed (eq conflict 'beside))
                 (find-file-hook (list (lambda ()
                                         (if killed (kill-buffer name)
                                           (with-current-buffer name (erase-buffer))))))
                 (result (car (romacs-checkpoint-recover))))
            (should (eq (plist-get (car (plist-get result :records)) :action) conflict))
            (should-not (plist-get result :ok))
            (if killed
                (progn (should-not (get-buffer name))
                       (should (string-search "killed" (plist-get result :error))))
              (should (zerop (buffer-size (get-buffer name))))
              (should (string-search name (plist-get result :error))))
            (should (file-exists-p (plist-get result :file)))))))))

(ert-deftest romacs-checkpoint-tests-an-unchanged-file-comes-back-dirty ()
  (rct--with
    (let* ((file (rct--file "a.txt" "disk\n")) (buffer (find-file-noselect file)))
      (with-current-buffer buffer
        (emacs-lisp-mode) (buffer-enable-undo)
        (goto-char (point-max)) (insert "typed") (undo-boundary) (goto-char 3))
      (let ((checkpoint (rct--crash)))
        (rct--forget buffer)
        (should (equal (romacs-checkpoint-stale) (list checkpoint)))
        (let* ((results (romacs-checkpoint-recover)) (restored (find-buffer-visiting file)))
          (should (equal (mapcar (lambda (r) (plist-get r :action)) (plist-get (car results) :records))
                         '(restore-file)))
          (should (plist-get (car results) :ok))
          (with-current-buffer restored
            (should (equal (buffer-string) "disk\ntyped"))
            (should (buffer-modified-p))
            ;; The file's own mode, not the one picked by hand.
            (should (eq major-mode 'text-mode))
            (should (= (point) 3))
            (undo-only)
            (should (equal (buffer-string) "disk\n")))
          (should (equal (rct--bytes file) "disk\n"))
          ;; This session's own checkpoint holds it now, the crashed one gone.
          (should (equal (rct--directory-files) (list (file-name-nondirectory romacs-checkpoint--file)))))))))

(ert-deftest romacs-checkpoint-tests-unreadable-file-releases-saved-drafts ()
  "An unreadable ordinary file must not bring saved drafts back at every start."
  (rct--with
    (let* ((file (rct--file "bin.dat.gz" "on disk"))
           (visitor (find-file-noselect file))
           (draft (rct--text "separate draft" "notes")))
      (with-current-buffer visitor (erase-buffer) (insert "edited"))
      (rct--crash)
      (mapc #'rct--forget (list visitor draft))
      (let ((file-name-handler-alist nil) (coding-system-for-write 'no-conversion))
        (write-region (substring (rct--bytes file) 0 12) nil file nil 'silent))
      (romacs-checkpoint-recover)
      (pcase-dolist (`(,name ,text ,target) '(("bin.dat.gz (recovered)" "edited" "copy.dat")
                                             ("separate draft" "notes" "notes.txt")))
        (with-current-buffer name
          (should (buffer-modified-p))
          (should (equal text (buffer-string)))
          (write-file (expand-file-name target rct-root))))
      (romacs-checkpoint-now)
      (should-not (rct--directory-files)))))

(ert-deftest romacs-checkpoint-tests-unreadable-archive-keeps-claim ()
  "A failed decompression cannot prove the edit is on disk."
  (require 'tar-mode)
  (rct--with
    (let* ((file (rct--file "truncated.tar.gz" (make-string 1024 0)))
           (parent (find-file-noselect file)) hash)
      (with-current-buffer parent
        (tar-new-entry "unsaved" 0)
        (setq hash (buffer-hash tar-data-buffer)))
      (rct--crash)
      (rct--forget parent)
      (let ((file-name-handler-alist nil) (coding-system-for-write 'no-conversion))
        (write-region (substring (rct--bytes file) 0 12) nil file nil 'silent))
      (let ((result (car (romacs-checkpoint-recover))))
        (should (plist-get result :error))
        (should (file-exists-p (plist-get result :file)))
        (with-current-buffer "truncated.tar.gz (recovered)"
          (should (buffer-modified-p))
          (should (equal hash (buffer-hash))))))))

(ert-deftest romacs-checkpoint-tests-a-saved-file-is-skipped-and-a-changed-one-comes-back-beside-it ()
  (rct--with
    (let* ((saved (rct--file "saved.txt" "old\n")) (changed (rct--file "changed.txt" "old\n")))
      (dolist (file (list saved changed))
        (with-current-buffer (find-file-noselect file) (goto-char (point-max)) (insert "new\n")))
      (rct--crash)
      (rct--forget (find-buffer-visiting saved))
      (rct--forget (find-buffer-visiting changed))
      (sleep-for 0.02)
      (rct--file "saved.txt" "old\nnew\n")
      (rct--file "changed.txt" "theirs\n")
      (let* ((result (car (romacs-checkpoint-recover)))
             (records (plist-get result :records))
             (actions (mapcar (lambda (r) (cons (plist-get r :buffer) (plist-get r :action))) records)))
        ;; What came back beside is in this session's checkpoint; the
        ;; crashed one is gone.
        (should (plist-get result :ok))
        (should (equal (rct--directory-files) (list (file-name-nondirectory romacs-checkpoint--file))))
        (should (member "changed.txt (recovered)" (rct--names romacs-checkpoint--file)))
        (should (equal (sort actions (lambda (a b) (string< (car a) (car b))))
                       '(("changed.txt" . conflict-beside) ("saved.txt" . already-saved))))
        (should-not (find-buffer-visiting saved))
        (should-not (find-buffer-visiting changed))
        (should (equal (rct--bytes changed) "theirs\n"))
        (with-current-buffer "changed.txt (recovered)"
          (should (equal (buffer-string) "old\nnew\n"))
          (should-not buffer-file-name)
          (should (buffer-modified-p))
          (should (string-search "changed on disk since checkpoint" (format "%s" header-line-format))))
        (should (plist-get (cl-find "changed.txt" records :key (lambda (r) (plist-get r :buffer)) :test #'equal)
                           :conflict))))))

(ert-deftest romacs-checkpoint-tests-text-buffers-come-back-and-edits-here-are-kept ()
  (rct--with
    (rct--text "rct-notes" "notes typed")
    (rct--text "rct-other" "carried")
    (rct--crash)
    (rct--forget (get-buffer "rct-notes"))
    (with-current-buffer (get-buffer "rct-other") (erase-buffer) (insert "edited here"))
    (should (plist-get (car (romacs-checkpoint-recover)) :ok))
    (should (equal (rct--directory-files) (list (file-name-nondirectory romacs-checkpoint--file))))
    (should (member "rct-other (recovered)" (rct--names romacs-checkpoint--file)))
    (with-current-buffer "rct-notes"
      (should (equal (buffer-string) "notes typed"))
      (should (buffer-modified-p)))
    (should (equal (with-current-buffer "rct-other" (buffer-string)) "edited here"))
    (should (equal (with-current-buffer "rct-other (recovered)" (buffer-string)) "carried"))))

(ert-deftest romacs-checkpoint-tests-a-live-sessions-checkpoint-is-never-taken ()
  (rct--with
    (rct--text "rct-draft" "text")
    (cl-letf (((symbol-function 'romacs-checkpoint--meta)
               (lambda () (list :version 1 :pid 1 :host (system-name) :boot-id (romacs-checkpoint--boot-id)))))
      (rename-file (plist-get (romacs-checkpoint-now) :file)
                   (expand-file-name "checkpoint-1-1.image" romacs-checkpoint-directory)))
    (setq romacs-checkpoint--file nil romacs-checkpoint--last-signature nil)
    (should-not (romacs-checkpoint-stale))
    (should-not (romacs-checkpoint-recover))
    (should (= (length (rct--directory-files)) 1))))

(ert-deftest romacs-checkpoint-tests-an-unreadable-checkpoint-stays ()
  (rct--with
    (with-file-modes #o700 (make-directory romacs-checkpoint-directory t))
    (let ((file (expand-file-name (format "checkpoint-%d-1.image" rct--dead-pid) romacs-checkpoint-directory)))
      (with-file-modes #o600 (with-temp-file file (insert "ROMACS-SESSION 1\nFORM 3 0 x\n\nbad")))
      (should (equal (romacs-checkpoint-stale) (list file)))
      (let ((result (car (romacs-checkpoint-recover))))
        (should-not (plist-get result :ok))
        (should (plist-get result :error)))
      ;; Kept, under this session's claim, which the next session takes over.
      (should (equal (rct--directory-files)
                     (list (format "claiming-%d-%s-checkpoint-%d-1.image" (emacs-pid) romacs-checkpoint--token
                                   rct--dead-pid))))
      (let ((warned nil))
        (cl-letf (((symbol-function 'display-warning) (lambda (_type message &rest _) (setq warned message))))
          (romacs-checkpoint--announce romacs-checkpoint-last-report))
        (should (string-search romacs-checkpoint-directory warned))))))

(ert-deftest romacs-checkpoint-tests-recovery-checkpoints-first-then-deletes-the-claim ()
  (rct--with
    (rct--text "rct-notes" "notes typed")
    (let ((old (rct--crash)))
      (rct--forget (get-buffer "rct-notes"))
      (romacs-checkpoint-mode 1)
      (romacs-checkpoint-recover)
      ;; The claim is gone; the one file left is this session's, holding
      ;; the recovered text.
      (should-not (file-exists-p old))
      (should (equal (rct--directory-files) (list (file-name-nondirectory romacs-checkpoint--file))))
      (should (eql (plist-get (plist-get (rct--form romacs-checkpoint--file) :checkpoint) :pid) (emacs-pid)))
      (should (equal (rct--names romacs-checkpoint--file) '("rct-notes"))))))

(ert-deftest romacs-checkpoint-tests-a-start-recovers-unless-a-restart-or-told-not-to ()
  (rct--with
    (rct--text "rct-notes" "notes typed")
    (rct--crash)
    (rct--forget (get-buffer "rct-notes"))
    (let ((warned nil))
      (cl-letf (((symbol-function 'display-warning) (lambda (_type message &rest _) (setq warned message))))
        ;; A planned restart's session: nothing.
        (let ((romacs-checkpoint--inhibit-recovery t)) (romacs-checkpoint--startup-check))
        (let ((warm-restart-last-report '(:buffers 1))) (romacs-checkpoint--startup-check))
        (should-not warned)
        (should-not (get-buffer "rct-notes"))
        ;; Told not to recover: it says so, and changes nothing.
        (let ((romacs-checkpoint-auto-recover nil)) (romacs-checkpoint--startup-check))
        (should (string-search "romacs-checkpoint-recover" warned))
        (should-not (get-buffer "rct-notes"))
        (should (= (length (romacs-checkpoint-stale)) 1))
        ;; Else it recovers.
        (romacs-checkpoint--startup-check)
        (should (equal (with-current-buffer "rct-notes" (buffer-string)) "notes typed"))
        (should-not (romacs-checkpoint-stale))))))

(ert-deftest romacs-checkpoint-tests-two-sessions-never-both-recover-one-checkpoint ()
  (rct--with
    (rct--text "rct-notes" "notes typed")
    (let ((old (rct--crash)))
      (rct--forget (get-buffer "rct-notes"))
      (let ((claim (romacs-checkpoint--claim (romacs-checkpoint--image old))))
        (should (file-exists-p claim))
        ;; The other session's rename finds it gone.
        (should-not (romacs-checkpoint--claim (romacs-checkpoint--image old)))
        ;; While this session lives, its claim is its own.
        (should-not (romacs-checkpoint-stale))))))

(ert-deftest romacs-checkpoint-tests-a-dead-restarts-claim-gives-back-its-unsaved-text-alone ()
  ;; A session restoring a planned restart's image died before its own
  ;; checkpoint held the text.  Its claim carries a whole session.
  (rct--with
    (let* ((warm-restart-directory rct-root) (kill-ring '("this session's"))
           (saved (rct--file "saved.txt" "saved\n")) (gone (rct--file "gone.txt" "gone\n")) (edited (rct--file "edited.txt" "disk\n"))
           (visits (mapcar #'find-file-noselect (list saved gone edited)))
           (view (rct--text "rct-view" "a page"))
           (dead (expand-file-name (format "claiming-%d-1-s.image" rct--dead-pid) (romacs-checkpoint--private-directory)))
           (names (lambda () (sort (mapcar #'buffer-name (cl-set-difference (buffer-list) rct-before)) #'string<))))
      (with-current-buffer (nth 2 visits) (goto-char (point-max)) (insert "typed\n"))
      (with-current-buffer view (set-buffer-modified-p nil))
      (delete-file gone)
      (warm-restart-write nil dead)
      (mapc #'rct--forget (cons view visits))
      (let ((result (car (romacs-checkpoint-recover))))
        (should (plist-get result :ok))
        (should (equal (funcall names) '("edited.txt" "gone.txt"))))
      (should (equal kill-ring '("this session's")))
      (with-current-buffer "edited.txt"
        (should (equal (list buffer-file-name (buffer-string) (buffer-modified-p)) (list edited "disk\ntyped\n" t))))
      (with-current-buffer "gone.txt" (should (equal (list (buffer-string) (buffer-modified-p)) '("gone\n" t))))
      (should-not (file-exists-p dead)))))

(define-derived-mode rct-view-mode special-mode "View" "A view with a text field its package saves.")
(defvar-local rct-typed nil "What a user typed in the view's field.")

(defun rct--view (name typed)
  "A view NAME whose package saves TYPED as data of its own."
  (with-current-buffer (get-buffer-create name)
    (rct-view-mode)
    (setq rct-typed typed)
    (setq-local desktop-save-buffer (lambda (_dir) (list :page 1 :field rct-typed)))
    (setq-local warm-restart-unsaved-data-function (lambda () rct-typed))
    (current-buffer)))

(ert-deftest romacs-checkpoint-tests-a-dead-restarts-claim-gives-back-a-views-unsaved-data ()
  ;; As its package wrote it: a view is never `buffer-modified-p' for it.
  (rct--with
    (let* ((warm-restart-directory rct-root)
           (desktop-buffer-mode-handlers (cons (cons 'rct-view-mode #'ignore) desktop-buffer-mode-handlers))
           (views (list (rct--view "rct-typed" "typed in a view") (rct--view "rct-idle" nil)))
           (dead (expand-file-name (format "claiming-%d-1-s.image" rct--dead-pid) (romacs-checkpoint--private-directory))))
      (warm-restart-write nil dead)
      (mapc #'rct--forget views)
      (let ((records (plist-get (car (romacs-checkpoint-recover)) :records)))
        (should (equal (mapcar (lambda (r) (plist-get r :action)) records) '(data-beside)))
        (with-current-buffer (plist-get (car records) :into)
          (should (equal (buffer-string) "typed in a view"))
          (should (buffer-modified-p))))
      (should-not (get-buffer "rct-idle (recovered)"))
      (should-not (file-exists-p dead)))))

(ert-deftest romacs-checkpoint-tests-an-older-images-view-data-comes-back-whole ()
  ;; Its writer could not say whether the data was saved anywhere else.
  (rct--with
    (let* ((record (list :id "view" :name "rct-view" :strategy 'handler :mode 'rct-view-mode
                         :directory rct-root :misc '(:page 1 :field "typed")))
           (result (romacs-checkpoint--recover-record record [] (make-hash-table :test #'equal))))
      (should (romacs-checkpoint--unsaved-record-p record))
      (should-not (romacs-checkpoint--unsaved-record-p (append record '(:unsaved nil))))
      ;; A view that saved nothing has nothing to lose, nor to keep a claim for.
      (should-not (romacs-checkpoint--unsaved-record-p (plist-put (copy-sequence record) :misc nil)))
      (with-current-buffer (plist-get result :into)
        (should (string-search ":field \"typed\"" (buffer-string)))))))

;;;; A planned restart's image

(defun rct--hand-over (server)
  "Write this session's image and name it as SERVER's next; the image."
  (let ((image (warm-restart-write)))
    (warm-restart--publish-pending image server)
    image))

(defun rct--claims ()
  "The claims in the checkpoint directory."
  (directory-files romacs-checkpoint-directory t "\\`claiming-"))

(ert-deftest romacs-checkpoint-tests-an-image-that-cannot-be-claimed-keeps-its-record ()
  (rct--with
    (let* ((warm-restart-directory rct-root) (warning-minimum-log-level :emergency)
           (notes (rct--text "rct-notes" "typed")) (image (rct--hand-over "rct")))
      (rct--forget notes)
      (make-directory romacs-checkpoint-directory)
      (set-file-modes romacs-checkpoint-directory #o755)
      (warm-restart-adopt-pending "rct")
      (should (equal (warm-restart--pending-image "rct") image))
      (should (equal (plist-get warm-restart-last-report :file) image))
      (should (warm-restart--keep-p warm-restart-last-report))
      ;; Its next start, the directory put right, settles it.
      (rct--forget (get-buffer "rct-notes"))
      (set-file-modes romacs-checkpoint-directory #o700)
      (warm-restart-adopt-pending "rct")
      (should (equal (with-current-buffer "rct-notes" (buffer-string)) "typed"))
      (should-not (or (file-exists-p (warm-restart-pending-file "rct")) (file-exists-p image) (rct--claims))))))

(ert-deftest romacs-checkpoint-tests-no-restart-whose-image-no-start-would-find ()
  (rct--with
    (let ((warm-restart-directory rct-root) (romacs-server-name nil) (kill-emacs-hook nil)
          (notes (rct--text "rct-notes" "typed")) ended)
      (make-directory romacs-checkpoint-directory)
      (set-file-modes romacs-checkpoint-directory #o755)
      (cl-letf (((symbol-function 'romacs-restart--spawn) (lambda (&rest _) (setq ended t)))
                ((symbol-function 'kill-emacs) (lambda (&rest _) (setq ended t))))
        (let ((err (should-error (romacs-restart t) :type 'user-error)))
          (should (string-search "not a private directory" (cadr err)))))
      (should-not (or ended warm-restart--operation))
      ;; This session goes on with its text: no copy of it stays behind.
      (should (buffer-live-p notes))
      (with-current-buffer notes (should (equal (list (buffer-string) (buffer-modified-p)) '("typed" t))))
      (should-not (directory-files rct-root nil "\\.image\\'")))))

(ert-deftest romacs-checkpoint-tests-a-vanished-files-text-is-held-before-its-image-goes ()
  (rct--with
    (let* ((warm-restart-directory rct-root) (file (rct--file "gone.txt" "gone\n"))
           (buffer (find-file-noselect file)))
      (delete-file file)
      (rct--hand-over "rct")
      (rct--forget buffer)
      (warm-restart-adopt-pending "rct")
      (with-current-buffer "gone.txt"
        (should (equal (list buffer-file-name (buffer-string) (buffer-modified-p)) (list file "gone\n" t))))
      (should-not (plist-get warm-restart-last-report :problems))
      (should-not (rct--claims))
      (should (equal (rct--names romacs-checkpoint--file) '("gone.txt"))))))

(defun rct--save-asks-p ()
  "Whether saving this buffer asks first, as nobody is there to answer."
  (condition-case nil (let ((inhibit-interaction t)) (save-buffer) nil) (inhibited-interaction t)))

(ert-deftest romacs-checkpoint-tests-a-vanished-files-text-outlives-what-took-its-place ()
  (rct--with
    (let* ((warm-restart-directory rct-root) (file (rct--file "gone.txt" "gone\n"))
           (buffer (find-file-noselect file)))
      (delete-file file)
      (rct--hand-over "rct")
      (rct--forget buffer)
      (rct--file "gone.txt" "another's\n")
      (warm-restart-adopt-pending "rct")
      (with-current-buffer "gone.txt"
        (should (equal (list buffer-file-name (buffer-string) (buffer-modified-p)) (list file "gone\n" t)))
        (should (rct--save-asks-p)))
      (should (equal (rct--bytes file) "another's\n"))
      (should (equal (rct--names romacs-checkpoint--file) '("gone.txt"))))))

(ert-deftest romacs-checkpoint-tests-a-file-back-after-its-buffer-is-a-change ()
  ;; Absent at the restore, then made anew with the time and size it had:
  ;; nobody read that one.  Until then a save writes, unasked.
  (dolist (back '(nil t))
    (rct--with
      (let* ((warm-restart-directory rct-root) (file (rct--file "a.txt" "disk\n"))
             (buffer (find-file-noselect file)) (time (file-attribute-modification-time (file-attributes file))))
        (with-current-buffer buffer (goto-char (point-max)) (insert "typed\n"))
        (rct--hand-over "rct")
        (rct--forget buffer)
        (delete-file file)
        (warm-restart-adopt-pending "rct")
        (when back
          (rct--file "a.txt" "DISK\n")
          (set-file-times file time))
        (with-current-buffer "a.txt"
          (should (equal (buffer-string) "disk\ntyped\n"))
          (should (eq (rct--save-asks-p) back)))
        (should (equal (rct--bytes file) (if back "DISK\n" "disk\ntyped\n")))))))

(ert-deftest romacs-checkpoint-tests-a-file-replaced-during-a-restart-is-a-change ()
  ;; With the size it had, and its time or any other: 1 is the time of each
  ;; file in a Nix store.  A buffer whose file nobody touched saves unasked.
  (dolist (replaced '(nil same (0 1)))
    (rct--with
      (let* ((warm-restart-directory rct-root) (file (rct--file "a.txt" "disk\n"))
             (buffer (find-file-noselect file)) (time (file-attribute-modification-time (file-attributes file))))
        (with-current-buffer buffer (goto-char (point-max)) (insert "typed\n"))
        (rct--hand-over "rct")
        (rct--forget buffer)
        (when replaced
          (let ((other (rct--file "other.txt" "DISK\n")))
            (set-file-times other (if (eq replaced 'same) time replaced))
            (rename-file other file t)))
        (warm-restart-adopt-pending "rct")
        (with-current-buffer "a.txt"
          (should (equal (buffer-string) "disk\ntyped\n"))
          ;; Nor does this session's own checkpoint take it for the file read.
          (should (eq (and (plist-get (car (plist-get (rct--form romacs-checkpoint--file) :buffers)) :disk-meta) t)
                      (not replaced)))
          (should (eq (rct--save-asks-p) (and replaced t))))
        (should (equal (rct--bytes file) (if replaced "DISK\n" "disk\ntyped\n")))))))

(ert-deftest romacs-checkpoint-tests-restoring-an-image-kept-elsewhere-deletes-no-namesake ()
  (rct--with
    (let* ((warm-restart-directory rct-root) (elsewhere (expand-file-name "kept/" rct-root))
           (notes (rct--text "rct-notes" "mine")) (kept (expand-file-name "s.image" elsewhere))
           (namesake (expand-file-name "s.image" rct-root))
           (claim (expand-file-name (format "claiming-%d-1-s.image" rct--dead-pid) (romacs-checkpoint--private-directory))))
      (make-directory elsewhere)
      (warm-restart-write nil kept)
      (with-current-buffer notes (insert ", and another's"))
      (warm-restart-write nil namesake)
      (copy-file namesake claim)
      (warm-restart--publish-pending namesake "rct")
      (rct--forget notes)
      (should-not (warm-restart--keep-p (warm-restart-restore-image kept)))
      (dolist (file (list kept namesake claim)) (should (file-exists-p file)))
      (should (equal (warm-restart--pending-image "rct") namesake)))))

(ert-deftest romacs-checkpoint-tests-a-quit-while-claiming-names-the-claim ()
  (dolist (startup '(nil t))
    (rct--with
      (let* ((warm-restart-directory rct-root) (warning-minimum-log-level :emergency)
             (notes (rct--text "rct-notes" "typed")) (image (rct--hand-over "rct")))
        (rct--forget notes)
        (cl-letf (((symbol-function 'warm-restart--claim-pending) (lambda (_) (signal 'quit nil))))
          (condition-case nil
              (progn (warm-restart-restore-image image startup)
                     (when startup (sleep-for 0.1)))
            (quit nil)))
        (should-not warm-restart--operation)
        (should (plist-get warm-restart-last-report :error))
        (should (equal (list (plist-get warm-restart-last-report :file)) (rct--claims)))))))

(defun rct--namesakes ()
  "An image of \"second\" named as one of \"first\" this process claimed and
kept: (CLAIM . IMAGE)."
  (let* ((image (expand-file-name "s.image" rct-root)) (notes (rct--text "rct-notes" "first")) claim)
    (warm-restart-write nil image)
    (setq claim (romacs-checkpoint--take image))
    (with-current-buffer notes (erase-buffer) (insert "second"))
    (warm-restart-write nil image)
    (rct--forget notes)
    (cons claim image)))

(ert-deftest romacs-checkpoint-tests-a-kept-claim-is-no-namesakes ()
  ;; Each image is settled as the file it was taken as.
  (rct--with
    (pcase-let* ((warm-restart-directory rct-root) (`(,claim . ,image) (rct--namesakes))
                 (before (rct--bytes claim)))
      (should-not (warm-restart--keep-p (warm-restart-restore-image image)))
      (should (equal (with-current-buffer "rct-notes" (buffer-string)) "second"))
      (should-not (file-exists-p image))
      (should (equal (rct--claims) (list claim)))
      (should (equal (rct--bytes claim) before)))))

(ert-deftest romacs-checkpoint-tests-keeping-an-older-view-names-the-surviving-file ()
  (rct--with
    (let* ((source (rct--file "s.image" "typed"))
           (image (romacs-checkpoint--image source))
           (state '(:records ((:id "view" :name "rct-view" :strategy handler :misc (:field "typed")))))
           (rename (symbol-function 'rename-file)))
      (set-file-modes source #o600)
      (let ((claim (romacs-checkpoint--claim image)))
        (should claim)
        (cl-letf (((symbol-function 'rename-file) (lambda (&rest _) (error "Keep failed"))))
          (let ((problem (warm-restart--settle image state)))
            (should (equal (plist-get problem :reason) "Keep failed"))
            (should (equal (plist-get problem :image) claim))))
        (should (equal (rct--bytes claim) "typed"))
        ;; Retry, with a C-g just as the rename succeeds.
        (let ((inhibit-quit nil) (quit-flag nil))
          (cl-letf (((symbol-function 'rename-file)
                     (lambda (&rest args)
                       (apply rename args)
                       (setq quit-flag t)
                       (romacs--maybe-quit))))
            (condition-case nil
                (progn (warm-restart--settle image state) (romacs--maybe-quit))
              (quit nil))))
        (should-not (file-exists-p claim))
        (let ((kept (romacs-checkpoint--image-file image)))
          (should (equal (romacs-checkpoint--kept) (list kept)))
          (should (equal (rct--bytes kept) "typed")))))))

(ert-deftest romacs-checkpoint-tests-a-claim-cut-short-names-where-the-image-is ()
  (let ((rename (symbol-function 'rename-file)))
    (dolist (renamed '(nil t))
      (rct--with
        (pcase-let* ((warm-restart-directory rct-root) (warning-minimum-log-level :emergency)
                     (`(,claim . ,image) (rct--namesakes)) (image-bytes (rct--bytes image)))
          (cl-letf (((symbol-function 'rename-file)
                     (lambda (&rest args) (when renamed (apply rename args)) (signal 'quit nil))))
            (warm-restart-restore-image image))
          (let ((named (plist-get warm-restart-last-report :file)))
            (should (plist-get warm-restart-last-report :error))
            (should-not (equal named claim))
            (should (eq (equal named image) (not renamed)))
            (should (equal (rct--bytes named) image-bytes))))))))

(ert-deftest romacs-checkpoint-tests-a-quit-while-settling-is-reported ()
  ;; Before the image went, which then stays, or after it did.
  (pcase-dolist (`(,function ,how ,kept) '((romacs-checkpoint-now :before t) (warm-restart--discard-image :after nil)
                                           (warm-restart--activate :before t)))
    (dolist (startup '(nil t))
      (rct--with
        (let* ((warm-restart-directory rct-root) (warning-minimum-log-level :emergency)
               (notes (rct--text "rct-notes" "typed")) (image (rct--hand-over "rct"))
               (quit (lambda (&rest _) (signal 'quit nil))))
          (rct--forget notes)
          (unwind-protect
              (progn (advice-add function how quit)
                     (condition-case nil
                         (let ((deadline (+ (float-time) 30)))
                           (warm-restart-restore-image image startup)
                           (while (and warm-restart--operation (< (float-time) deadline)) (sleep-for 0.02)))
                       (quit nil)))
            (advice-remove function quit))
          (should-not warm-restart--operation)
          (should warm-restart-last-report)
          (should (equal (with-current-buffer "rct-notes" (buffer-string)) "typed"))
          (should (eq (and (warm-restart--keep-p warm-restart-last-report) t) kept))
          (should (eq (and (rct--claims) t) kept))
          (when kept (should (equal (rct--claims) (list (plist-get warm-restart-last-report :file))))))))))

;; A quit there ended the whole restore: no unseen buffer came back, and no
;; other shell or view took up its work.
(ert-deftest romacs-checkpoint-tests-a-quit-as-the-shown-buffers-start-ends-only-that ()
  (dolist (cut '(function function-error activation activation-error windows))
    (rct--with
      (let* ((warm-restart-directory rct-root) (warning-minimum-log-level :emergency) (names '("rct-a" "rct-b" "rct-c"))
             (ran nil) (orphans-closed nil) (cuts 0) (image nil)
             (fail (lambda (&rest _)
                     (when (= (cl-incf cuts) 1)
                       (if (memq cut '(function-error activation-error)) (error "Cut") (signal 'quit nil)))))
             (warm-restart-activate-functions
              (append (and (memq cut '(function function-error)) (list fail)) (list (lambda () (push 'other ran)))))
             (advised (pcase cut ((or 'activation 'activation-error) 'warm-restart--activate) ('windows 'warm-restart--show-windows)))
             (texts (mapcar (lambda (name) (rct--text name (concat name " typed"))) names)) (shown (rct--text "rct-shown" "seen")))
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer shown)
          (setq image (rct--hand-over "rct"))
          (switch-to-buffer "*scratch*")
          (mapc #'rct--forget (cons shown texts))
          (unwind-protect
              (cl-letf (((symbol-function 'romacs-keeper-attached-p) #'always)
                        ((symbol-function 'romacs-keeper-close-orphans) (lambda () (setq orphans-closed t))))
                (when advised (advice-add advised :before fail))
                (warm-restart-restore-image image t)
                (let ((deadline (+ (float-time) 30)))
                  (while (and warm-restart--operation (< (float-time) deadline)) (sleep-for 0.02))))
            (when advised (advice-remove advised fail))))
        (should-not warm-restart--operation)
        (should-not (bound-and-true-p warm-restart-windows-awaited))
        (dolist (name (cons "rct-shown" names)) (should (get-buffer name)))
        (dolist (name names)
          (should (equal (with-current-buffer name (buffer-string)) (concat name " typed"))))
        (should (equal ran '(other)))
        (let ((report warm-restart-last-report) (kept (not (eq cut 'function-error))))
          (should-not (plist-get report :error))
          (should (= (plist-get report :buffers) (plist-get report :records)))
          (should (= (cl-count-if (lambda (problem) (plist-get problem :activate)) (plist-get report :problems)) 1))
          ;; A step that failed by itself is only named, as before.
          (should (eq (and (warm-restart--keep-p report) t) kept))
          (should (eq orphans-closed (not kept)))
          (should (equal (rct--claims) (and kept (list (plist-get report :file))))))))))

(ert-deftest romacs-checkpoint-tests-a-quit-while-settling-a-recovery-is-reported ()
  (rct--with
    (let ((notes (rct--text "rct-notes" "typed")))
      (rct--crash)
      (rct--forget notes)
      (cl-letf (((symbol-function 'romacs-checkpoint-now) (lambda () (signal 'quit nil))))
        (let ((result (car (condition-case nil (romacs-checkpoint-recover) (quit nil)))))
          (should (and result (not (plist-get result :ok)) (plist-get result :error)))
          (should (equal (list (plist-get result :file)) (rct--claims))))))))

(ert-deftest romacs-checkpoint-tests-a-recovery-cut-short-names-its-claim ()
  ;; The claim is this process's, which no retry here finds: the result has
  ;; to say where the text is.
  (dolist (cut '((rename-file quit) (warm-restart--read quit) (warm-restart--read error "cut")))
    (rct--with
      (let ((notes (rct--text "rct-notes" "typed")))
        (rct--crash)
        (rct--forget notes)
        (pcase-let ((`(,function . ,condition) cut)
                    (cutting (lambda (original &rest arguments)
                               (when (eq (car cut) 'rename-file) (apply original arguments))
                               (signal (nth 1 cut) (cddr cut)))))
          (advice-add function :around cutting)
          (let ((result (unwind-protect (car (condition-case nil (romacs-checkpoint-recover) (quit nil)))
                          (advice-remove function cutting))))
            (should (= (length (rct--claims)) 1))
            (should (equal (plist-get result :file) (car (rct--claims))))
            (should-not (plist-get result :ok))
            (should (equal (plist-get result :error) (error-message-string condition)))
            (should (string-search (car (rct--claims)) (car (romacs-checkpoint--summary (list result)))))))))))

(ert-deftest romacs-checkpoint-tests-an-error-after-the-claim-loses-nothing ()
  ;; The rename was made: what comes next finds the text there.
  (rct--with
    (let ((notes (rct--text "rct-notes" "typed")))
      (rct--crash)
      (rct--forget notes)
      (cl-letf* ((rename (symbol-function 'rename-file)) (cut nil)
                 ((symbol-function 'rename-file)
                  (lambda (&rest arguments)
                    (apply rename arguments)
                    (unless cut (setq cut t) (error "Cut")))))
        (should (plist-get (car (romacs-checkpoint-recover)) :ok)))
      (should (equal (with-current-buffer "rct-notes" (buffer-string)) "typed"))
      (should-not (rct--claims)))))

(ert-deftest romacs-checkpoint-tests-recovery-names-the-unsaved-buffers-it-never-held ()
  (rct--with
    (rct--text "rct-notes" "notes typed")
    (with-current-buffer (rct--text "rct-blocked" "BLOCKEDSECRET")
      (add-hook 'warm-restart-blocker-functions (lambda () "busy") nil t))
    (rct--crash)
    (rct--forget (get-buffer "rct-notes"))
    (let ((results (romacs-checkpoint-recover)))
      (should (equal (plist-get (car results) :left-out) '("rct-blocked")))
      (should (cdr (romacs-checkpoint--summary results)))
      (should (string-search "never checkpointed, lost: rct-blocked" (car (romacs-checkpoint--summary results)))))))

(ert-deftest romacs-checkpoint-tests-a-dev-shm-file-stays-off-the-disk ()
  (skip-unless (file-writable-p "/dev/shm/"))
  (rct--with
    (let ((file (make-temp-file "/dev/shm/romacs-ckpt-")))
      (unwind-protect
          (progn
            (with-current-buffer (find-file-noselect file) (insert "SHMSECRET"))
            (rct--text "rct-plain" "plain text")
            (let ((bytes (rct--bytes (plist-get (romacs-checkpoint-now) :file))))
              (should (string-search "plain text" bytes))
              (should-not (string-search "SHMSECRET" bytes))))
        (delete-file file)))))

(ert-deftest romacs-checkpoint-tests-the-idle-timer-waits-for-a-quiet-moment ()
  (rct--with
    (rct--text "rct-draft" "text")
    ;; Batch sessions never checkpoint from the timer.
    (romacs-checkpoint--on-idle)
    (should-not (rct--directory-files))
    (let ((noninteractive nil))
      (cl-letf (((symbol-function 'input-pending-p) #'always)) (romacs-checkpoint--on-idle))
      (should-not (rct--directory-files))
      (cl-letf (((symbol-function 'minibuffer-depth) (lambda () 1))) (romacs-checkpoint--on-idle))
      (should-not (rct--directory-files))
      (romacs-checkpoint--on-idle)
      (should (romacs-checkpoint--collect t))
      (should (= (length (rct--directory-files)) 1)))))

(ert-deftest romacs-checkpoint-tests-a-planned-restart-is-told-from-a-crash ()
  (rct--with
    (let ((warm-restart-directory rct-root) (romacs-server-name nil) (command-line-args '("romacs")))
      (cl-letf (((symbol-function 'romacs-checkpoint--read-file) #'ignore))
        (should-not (romacs-checkpoint-restart-under-way-p))
        (let ((command-line-args '("romacs" "--restore" "x.image")))
          (should (romacs-checkpoint-restart-under-way-p)))
        (let ((warm-restart--operation 'restore)) (should (romacs-checkpoint-restart-under-way-p)))
        ;; A restart that only waits to begin restores nothing here.
        (let ((timer (run-at-time 3600 nil #'warm-restart--request-check nil)))
          (unwind-protect (should-not (romacs-checkpoint-restart-under-way-p)) (cancel-timer timer)))
        (let ((romacs-server-name "probe"))
          (should-not (romacs-checkpoint-restart-under-way-p))
          ;; The record of an image claimed already is no restart's.
          (let ((image (expand-file-name "x.image" rct-root)))
            (write-region image nil (expand-file-name "pending-probe" rct-root))
            (should-not (romacs-checkpoint-restart-under-way-p))
            (write-region "image" nil image)
            (should (romacs-checkpoint-restart-under-way-p)))))
      ;; This process's own command line.
      (should-not (romacs-checkpoint-restart-under-way-p)))))

(ert-deftest romacs-checkpoint-tests-probe-and-writer-share-the-pending-path ()
  (rct--with
    (let ((process-environment (cons (concat "XDG_STATE_HOME=" rct-root) process-environment))
          (romacs-checkpoint-directory nil)
          (romacs-server-name "probe"))
      (dolist (custom (list nil (expand-file-name "images" rct-root)))
        (let* ((warm-restart-directory custom)
               (dir (or custom (expand-file-name "romacs/warm-restart/" rct-root)))
               (image (expand-file-name "session.image" dir))
               (pending (expand-file-name "pending-probe" dir)))
          (should-not (romacs-checkpoint-restart-under-way-p))
          (should (equal (romacs-checkpoint--directory) (expand-file-name "checkpoints/" dir)))
          (should-not (file-exists-p dir))
          (should (equal (warm-restart-pending-file "probe") pending))
          (should (= (file-modes dir) #o700))
          (write-region "image" nil image)
          (warm-restart--publish-pending image "probe")
          (should (romacs-checkpoint-restart-under-way-p))
          (warm-restart--claim-pending image)
          (should-not (romacs-checkpoint-restart-under-way-p)))))))

;;;; What never reaches the disk

(defun rct--images ()
  "The bytes of a fresh checkpoint and of a restart image, concatenated."
  (let ((image (expand-file-name "restart.image" rct-root)))
    (setq romacs-checkpoint--last-signature nil)
    (warm-restart-write nil image)
    (concat (rct--bytes (plist-get (romacs-checkpoint-now) :file)) (rct--bytes image))))

(ert-deftest romacs-checkpoint-tests-epa-plaintext-stays-out-whatever-the-mode ()
  (require 'epa-file)
  (rct--with
    (rct--text "rct-plain" "plain text")
    (let ((auto-encryption-mode nil) (kill-ring nil) (kill-ring-yank-pointer nil))
      ;; `insert-file' of an encrypted file into a draft named as no
      ;; encrypted one, then a mode change.
      (with-current-buffer (rct--text "rct-draft.txt" "draft ")
        (epa-file-decode-and-insert "EPASECRET" (expand-file-name "x.txt.gpg" rct-root) nil nil nil nil)
        (text-mode)
        (copy-region-as-kill (point-min) (point-max)))
      (should (warm-restart--secret-p (car kill-ring)))
      (let ((bytes (rct--images)))
        (should (string-search "plain text" bytes))
        (should-not (string-search "EPASECRET" bytes))
        (should-not (string-search "draft EPA" bytes))))))

(ert-deftest romacs-checkpoint-tests-org-crypt-plaintext-and-its-undo-stay-out ()
  (require 'org-crypt)
  (rct--with
    (rct--text "rct-plain" "plain text")
    (with-current-buffer (rct--text "rct-notes.org" "" #'org-mode)
      (buffer-enable-undo)
      (insert "* Diary :crypt:\n-----BEGIN PGP MESSAGE-----\nCIPHER\n-----END PGP MESSAGE-----\n")
      (undo-boundary)
      (cl-letf (((symbol-function 'epg-make-context) #'ignore)
                ((symbol-function 'epg-decrypt-string) (lambda (_c _t) "ORGSECRET\n"))
                ((symbol-function 'epg-encrypt-string)
                 (lambda (&rest _) "-----BEGIN PGP MESSAGE-----\nCIPHER2\n-----END PGP MESSAGE-----\n"))
                ((symbol-function 'org-crypt-key-for-heading) #'ignore)
                ((symbol-function 'org-crypt-check-auto-save) #'ignore))
        (goto-char (point-min))
        (org-decrypt-entry)
        (should (string-search "ORGSECRET" (buffer-string)))
        (let ((bytes (rct--images)))
          (should (string-search "plain text" bytes))
          (should-not (string-search "ORGSECRET" bytes)))
        ;; Encrypted again, the plaintext is left in the undo only.
        (undo-boundary)
        (goto-char (point-min))
        (org-encrypt-entry)
        (should-not (string-search "ORGSECRET" (buffer-string)))
        (should-not (string-search "ORGSECRET" (rct--images)))))))

(ert-deftest romacs-checkpoint-tests-memory-only-files-stay-out-without-the-defaults ()
  (rct--with
    (let* ((runtime (make-temp-file "romacs-ckpt-run-" t))
           (link (expand-file-name "ram-alias.txt" rct-root))
           (process-environment (cons (concat "XDG_RUNTIME_DIR=" runtime) process-environment))
           (find-file-hook nil) (after-change-major-mode-hook nil))
      (unwind-protect
          (progn
            (rct--text "rct-plain" "plain text")
            (with-current-buffer (find-file-noselect (expand-file-name "entry.txt" runtime))
              (should-not warm-restart-left-out)
              (insert "RAMSECRET"))
            ;; Symlink to a RAM file removed after visit: truename still guards it.
            (make-symbolic-link (expand-file-name "linked.txt" runtime) link)
            (with-current-buffer (find-file-noselect link)
              (insert "LINKEDRAMSECRET")
              (delete-file link))
            (let ((bytes (rct--images)))
              (should (string-search "plain text" bytes))
              (should-not (string-search "RAMSECRET" bytes))
              (should-not (string-search "LINKEDRAMSECRET" bytes))))
        (delete-directory runtime t)))))

(ert-deftest romacs-checkpoint-tests-copy-to-buffer-from-epa-stays-starred ()
  (require 'epa-file)
  (rct--with
    (let ((gpg (generate-new-buffer "rct-copy.gpg"))
          (draft (rct--text "rct-draft" "draft "))
          (plain (rct--text "rct-plain" "plain text")))
      (ignore plain)
      (with-current-buffer gpg
        (epa-file-decode-and-insert "EPASTREAMSECRET" (expand-file-name "x.txt.gpg" rct-root) t nil nil nil)
        (copy-to-buffer draft (point-min) (point-max)))
      (with-current-buffer draft
        (buffer-enable-undo)
        (should (string-search "EPASTREAMSECRET" (buffer-string)))
        (undo-boundary)
        (delete-region (point-min) (point-max))
        (insert "after delete")
        (undo-boundary))
      (let ((bytes (rct--images)))
        (should (string-search "plain text" bytes))
        (should-not (string-search "EPASTREAMSECRET" bytes))))))

(defvar rct--handler-calls nil "The operations `rct--remote-handler' was asked.")
(defvar rct--offline nil "Non-nil while `rct--remote-handler' fails every operation.")

(defun rct--remote-handler (operation &rest args)
  "A remote file's handler: OPERATION is recorded, and it fails while
`rct--offline', else runs as on a local file."
  (push operation rct--handler-calls)
  (if rct--offline
      (error "Handler called: %s" operation)
    (let ((inhibit-file-name-handlers (cons #'rct--remote-handler inhibit-file-name-handlers))
          (inhibit-file-name-operation operation))
      (apply operation args))))

(ert-deftest romacs-checkpoint-tests-the-scan-calls-no-file-name-handler ()
  (rct--with
    (let ((file-name-handler-alist (cons (cons "\\`/rct-remote:" #'rct--remote-handler) file-name-handler-alist))
          (rct--handler-calls nil) old)
      (with-current-buffer (generate-new-buffer "remote.txt")
        (setq buffer-file-name "/rct-remote:host:/remote.txt"
              buffer-file-truename buffer-file-name)
        (set-visited-file-modtime '(26000 100))
        (insert "remote typed"))
      (rct--text "rct-plain" "plain text")
      ;; The edit locked the file through its handler; the scan asks nothing.
      (setq rct--handler-calls nil)
      (let ((rct--offline t)) (setq old (rct--crash)))
      (should-not rct--handler-calls)
      (should (string-search "remote typed" (rct--bytes old)))
      ;; Recovered, it comes back beside it, its file never looked at.
      (rct--forget (get-buffer "remote.txt"))
      (setq rct--handler-calls nil)
      (let* ((result (car (romacs-checkpoint-recover))) (records (plist-get result :records)))
        (should (plist-get result :ok))
        (should (equal (rct--directory-files) (list (file-name-nondirectory romacs-checkpoint--file))))
        (should (eq (plist-get (cl-find "remote.txt" records :key (lambda (r) (plist-get r :buffer)) :test #'equal)
                               :action)
                    'conflict-beside))
        (should-not (file-exists-p old)))
      (should-not (cl-intersection rct--handler-calls
                                   '(file-attributes file-exists-p file-truename insert-file-contents
                                     verify-visited-file-modtime file-modes file-remote-p
                                     abbreviate-file-name))))))

;; Decrypted in an indirect buffer: its base, holding the text, is kept
;; out too, with every other indirect buffer of it.
(ert-deftest romacs-checkpoint-tests-text-decrypted-in-an-indirect-buffer-stays-out ()
  (require 'epa-file)
  (require 'org-crypt)
  (rct--with
    (rct--text "rct-plain" "plain text")
    (let ((epa-base (rct--text "rct-epa-base" "draft ")))
      (with-current-buffer (make-indirect-buffer epa-base "rct-epa-view")
        (epa-file-decode-and-insert "EPASECRET" (expand-file-name "x.txt.gpg" rct-root) nil nil nil nil))
      (make-indirect-buffer epa-base "rct-epa-sibling"))
    (let ((org-base (rct--text "rct-org-base" "" #'org-mode)))
      (with-current-buffer org-base
        (buffer-enable-undo)
        (insert "* Diary :crypt:\n-----BEGIN PGP MESSAGE-----\nCIPHER\n-----END PGP MESSAGE-----\n"))
      (with-current-buffer (make-indirect-buffer org-base "rct-org-view")
        (org-mode)
        (cl-letf (((symbol-function 'epg-make-context) #'ignore)
                  ((symbol-function 'epg-decrypt-string) (lambda (_c _t) "ORGSECRET\n"))
                  ((symbol-function 'org-crypt-key-for-heading) #'ignore)
                  ((symbol-function 'org-crypt-check-auto-save) #'ignore))
          (goto-char (point-min))
          (org-decrypt-entry)
          (undo-boundary)
          (goto-char (point-min))
          (org-encrypt-entry))))
    (should (with-current-buffer "rct-org-base" (warm-restart-kept-out-reason)))
    (let ((bytes (rct--images)))
      (should (string-search "plain text" bytes))
      (dolist (secret '("EPASECRET" "ORGSECRET")) (should-not (string-search secret bytes))))))

;;;; Trust

(ert-deftest romacs-checkpoint-tests-a-directory-not-private-is-never-used ()
  (rct--with
    (rct--text "rct-draft" "text")
    (dolist (modes '(#o777 #o720))
      (make-directory romacs-checkpoint-directory t)
      (set-file-modes romacs-checkpoint-directory modes)
      (should-error (romacs-checkpoint-now))
      (write-region "x" nil (expand-file-name (format "checkpoint-%d-1.image" rct--dead-pid) romacs-checkpoint-directory))
      (let ((warned nil))
        (cl-letf (((symbol-function 'display-warning) (lambda (_type message &rest _) (setq warned message))))
          (should-not (romacs-checkpoint-stale))
          (should-not (romacs-checkpoint-recover)))
        (should (string-search "not a private directory" warned)))
      (delete-directory romacs-checkpoint-directory t))
    ;; A symlink to a private directory is not one.
    (let ((real (expand-file-name "real/" rct-root)))
      (with-file-modes #o700 (make-directory real))
      (make-symbolic-link (directory-file-name real) (directory-file-name romacs-checkpoint-directory))
      (should-error (romacs-checkpoint-now)))))

(ert-deftest romacs-checkpoint-tests-a-checkpoint-file-not-private-is-never-read ()
  (rct--with
    (rct--text "rct-notes" "notes typed")
    (let ((old (rct--crash)))
      (rct--forget (get-buffer "rct-notes"))
      (set-file-modes old #o644)
      (should-not (romacs-checkpoint-stale))
      (should-not (romacs-checkpoint--claim (romacs-checkpoint--image old)))
      (should (eq (romacs-checkpoint--file-status old) 'untrusted))
      ;; Nor is a symlink to a private one.
      (set-file-modes old #o600)
      (let ((elsewhere (expand-file-name "elsewhere.image" rct-root)))
        (rename-file old elsewhere)
        (make-symbolic-link elsewhere old)
        (should-not (romacs-checkpoint-stale))
        (should-not (get-buffer "rct-notes"))))))

;; The GUI's quit runs no `kill-emacs-hook': once confirmed, it deletes
;; the checkpoint itself.
(defvar romacs-gui-quit-requested)
(defvar romacs-gui-pending)

(ert-deftest romacs-checkpoint-tests-a-confirmed-gui-quit-lets-the-text-go ()
  (unless (fboundp 'romacs-gui-quit-confirmed) (load "romacs-startup" nil t))
  (rct--with
    (rct--text "rct-draft" "typed")
    (let ((own (plist-get (romacs-checkpoint-now) :file)) (romacs-gui-quit-requested nil)
          (romacs-gui-pending nil))
      (with-temp-buffer
        (romacs-gui-confirm-quit)
        (romacs-gui-answer-no))
      (should (file-exists-p own))
      (should-not romacs-gui-quit-requested)
      (with-temp-buffer
        (romacs-gui-confirm-quit)
        (romacs-gui-answer-yes))
      (should romacs-gui-quit-requested)
      (should-not (file-exists-p own)))))

;;;; Reading less

(ert-deftest romacs-checkpoint-tests-a-live-owner-is-told-from-the-name-alone ()
  (rct--with
    (romacs-checkpoint--own)
    (make-directory romacs-checkpoint-directory t)
    (set-file-modes romacs-checkpoint-directory #o700)
    (let ((file (expand-file-name (format "checkpoint-%d-%s.image" (emacs-pid) romacs-checkpoint--token)
                                  romacs-checkpoint-directory)))
      (with-file-modes #o600 (write-region "not an image" nil file))
      (cl-letf (((symbol-function 'romacs-checkpoint--read-meta) (lambda (_) (error "Read"))))
        (should (eq (romacs-checkpoint--file-status file) 'self))))))

(ert-deftest romacs-checkpoint-tests-the-form-is-read-without-the-text ()
  (rct--with
    (rct--text "rct-λ" (concat "λ text " (make-string 70000 ?x)))
    (let* ((file (plist-get (romacs-checkpoint-now) :file)) (reads nil))
      (cl-letf* ((real (symbol-function 'romacs-checkpoint--read-bytes))
                 ((symbol-function 'romacs-checkpoint--read-bytes)
                  (lambda (f beg end) (push (- end beg) reads) (funcall real f beg end))))
        (should (equal (romacs-checkpoint--read-form file) (car (romacs--session-image-read file)))))
      (should (< (apply #'+ reads) 60000))
      (should (eql (plist-get (romacs-checkpoint--read-meta file) :pid) (emacs-pid)))
      ;; A form that differs from its digest is no form.
      (let ((bytes (rct--bytes file)) (coding-system-for-write 'no-conversion))
        (with-temp-file file
          (set-buffer-multibyte nil)
          (insert (replace-regexp-in-string ":schema" ":schemb" bytes t t))))
      (should-error (romacs-checkpoint--read-form file))
      (should-not (romacs-checkpoint--read-meta file)))))

;;;; Settling

(ert-deftest romacs-checkpoint-tests-the-claim-goes-only-once-this-sessions-checkpoint-holds-it ()
  (rct--with
    (rct--text "rct-notes" "notes typed")
    (let ((old (rct--crash)))
      (rct--forget (get-buffer "rct-notes"))
      ;; No checkpoint written: the claim stays.
      (cl-letf (((symbol-function 'romacs-checkpoint-now) #'ignore))
        (let ((result (car (romacs-checkpoint-recover))))
          (should-not (plist-get result :ok))
          (should (string-search "does not hold" (plist-get result :error)))))
      (should (= (length (rct--directory-files)) 1))
      (should (string-prefix-p "claiming-" (car (rct--directory-files))))
      (rct--forget (get-buffer "rct-notes"))
      ;; Its claimer died; the mode off, recovery writes this session's
      ;; checkpoint itself.
      (setq old (expand-file-name (format "claiming-%d-1-checkpoint-%d-1.image" rct--dead-pid rct--dead-pid)
                                  romacs-checkpoint-directory))
      (rename-file (expand-file-name (car (rct--directory-files)) romacs-checkpoint-directory) old)
      (should (plist-get (car (romacs-checkpoint-recover)) :ok))
      (should-not romacs-checkpoint-mode)
      (should-not (file-exists-p old))
      (should (equal (rct--names romacs-checkpoint--file) '("rct-notes")))
      (should (memq #'romacs-checkpoint--at-exit kill-emacs-hook))
      (should (memq #'romacs-checkpoint--after-save after-save-hook)))))

;;;; What is on disk now

(ert-deftest romacs-checkpoint-tests-a-file-is-hashed-as-its-buffer-read-it ()
  (rct--with
    (let ((raw (expand-file-name "raw.bin" rct-root)) (dos (expand-file-name "dos.txt" rct-root)))
      (let ((coding-system-for-write 'no-conversion)) (write-region "a\r\nb\377\r\n" nil raw))
      (let ((coding-system-for-write 'utf-8-dos)) (write-region "λ\nb\n" nil dos))
      (with-current-buffer (find-file-noselect raw nil t) (goto-char (point-max)) (insert "c"))
      (with-current-buffer (find-file-noselect dos) (goto-char (point-max)) (insert "c\n"))
      (rct--crash)
      ;; Saved by someone else after the crash, byte for byte the same text.
      (with-current-buffer (find-buffer-visiting raw) (let ((coding-system-for-write 'no-conversion))
                                                        (write-region nil nil raw)))
      (with-current-buffer (find-buffer-visiting dos) (write-region nil nil dos))
      (rct--forget (find-buffer-visiting raw))
      (rct--forget (find-buffer-visiting dos))
      (let ((records (plist-get (car (romacs-checkpoint-recover)) :records)))
        (should (equal (sort (mapcar (lambda (r) (plist-get r :action)) records) #'string<)
                       '(already-saved already-saved)))))))

(ert-deftest romacs-checkpoint-tests-the-same-time-on-another-file-is-a-change ()
  (rct--with
    (let ((file (rct--file "a.txt" "aaaa\n")))
      (with-current-buffer (find-file-noselect file) (goto-char (point-max)) (insert "typed\n"))
      (let ((modtime (file-attribute-modification-time (file-attributes file))))
        (rct--crash)
        (rct--forget (find-buffer-visiting file))
        ;; Replaced by another file of the same size, its time set back.
        (let ((other (rct--file "b.txt" "bbbb\n")))
          (rename-file other file t)
          (set-file-times file modtime))
        (let ((records (plist-get (car (romacs-checkpoint-recover)) :records)))
          (should (equal (mapcar (lambda (r) (plist-get r :action)) records) '(conflict-beside))))
        (should (equal (rct--bytes file) "bbbb\n"))))))

;;; romacs-checkpoint-tests.el ends here
