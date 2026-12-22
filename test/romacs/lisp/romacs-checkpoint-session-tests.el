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

(declare-function widget-before-change "wid-edit" (from to))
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

(ert-deftest romacs-checkpoint-session-two-copies-of-one-text-come-back-in-each-session ()
  ;; A session that ended between writing its own image and letting go of
  ;; the one it restored left both, and two sessions start together: each
  ;; claims one, and has its text.  Shown twice, never lost.
  (rct--with
    (let ((warm-restart-directory rct-root) older newer)
      (rct--text "rct-notes" "a note")
      (setq newer (rct--crash) older (concat (file-name-directory newer) (format "claiming-%d-1-s.image" rct--dead-pid)))
      (copy-file newer older)
      (set-file-times older (time-subtract nil 60))
      (rcs--forget "rct-notes")
      ;; The other session has the newer one already.
      (setq newer (romacs-checkpoint--claim (romacs-checkpoint--image newer)))
      (let ((result (cl-letf* ((status (symbol-function 'romacs-checkpoint--file-status))
                               ((symbol-function 'romacs-checkpoint--file-status)
                                (lambda (file) (if (equal file newer) 'live (funcall status file)))))
                      (car (romacs-checkpoint-recover (list older))))))
        (should (equal (rcs--string "rct-notes") "a note"))
        (should (plist-get result :ok))
        ;; The other session's is its own to let go of.
        (should (equal (rct--claims) (list newer)))))))

;; Read whole or not at all, and only a live session has a text there.
(ert-deftest romacs-checkpoint-session-a-newer-image-that-says-nothing ()
  (pcase-dolist (`(,cut . ,owner) '((t . live) (t . dead) (nil . dead)))
    (rct--with
      (let ((warm-restart-directory rct-root) older newer)
        (rct--text "rct-notes" "a note")
        (setq newer (rct--crash) older (concat (file-name-directory newer) (format "claiming-%d-1-s.image" rct--dead-pid)))
        (copy-file newer older)
        (set-file-times older (time-subtract nil 60))
        (let ((bytes (rct--bytes newer)) (coding-system-for-write 'no-conversion))
          (when cut (write-region (substring bytes 0 -1) nil newer nil 'silent)))
        (rcs--forget "rct-notes")
        (cl-letf* ((status (symbol-function 'romacs-checkpoint--file-status))
                   ((symbol-function 'romacs-checkpoint--file-status)
                    (lambda (file) (if (equal file newer) owner (funcall status file)))))
          (should (plist-get (car (romacs-checkpoint-recover (list older))) :ok)))
        (should (equal (rcs--string "rct-notes") "a note"))
        (should (file-exists-p newer))))))

;; Text here in a buffer is no reason to let go of an image either.
(ert-deftest romacs-checkpoint-session-a-text-that-is-here-is-held-before-its-image-goes ()
  (rct--with
    (let ((warm-restart-directory rct-root))
      (rct--text "rct-notes" "a note")
      (rct--crash)
      (cl-letf (((symbol-function 'romacs-checkpoint--write-image) #'ignore))
        (should-not (plist-get (car (romacs-checkpoint-recover)) :ok)))
      (should (= (length (rct--claims)) 1))
      (should (equal (rcs--holding "a note") '("rct-notes"))))))

;; Marked read-only by its user, a draft is no view.
(ert-deftest romacs-checkpoint-session-a-read-only-draft-is-unsaved ()
  (rct--with
    (let ((warm-restart-directory rct-root) (desktop-buffer-mode-handlers nil))
      (with-current-buffer (rct--text "rct-notes" "a draft") (setq buffer-read-only t))
      (with-current-buffer (rct--view "rct-page" nil)
        (setq-local desktop-save-buffer nil)
        (let ((inhibit-read-only t)) (insert "a page")))
      (let ((plan (let ((warm-restart-fresh 'unsaved)) (warm-restart--fresh-plan (warm-restart-plan)))))
        (should (member "rct-notes" (mapcar (lambda (e) (plist-get e :name)) (plist-get plan :buffers))))
        (should-not (member "rct-page" (mapcar (lambda (e) (plist-get e :name)) (plist-get plan :buffers)))))
      (rct--crash)
      (rcs--forget "rct-notes" "rct-page")
      (rcs--start (setq romacs-checkpoint--start-with 'clean))
      (should (equal (rcs--string "rct-notes") "a draft"))
      (should (member "rct-notes" (rct--names (rct--own)))))))

(defun rcs--holds-as-recorded-p (file)
  "Whether each text in image FILE is the one its record tells of."
  (pcase-let ((`(,form . ,blobs) (warm-restart--read file)))
    (cl-loop for record in (plist-get form :buffers) for blob = (plist-get record :blob)
             always (or (null blob)
                        (with-temp-buffer
                          (when (plist-get record :unibyte) (set-buffer-multibyte nil))
                          (insert (aref blobs blob))
                          (equal (buffer-hash) (plist-get record :hash)))))))

;; Packages run while an image is made, and may change a buffer in it.
(ert-deftest romacs-checkpoint-session-an-image-holds-the-text-its-records-tell-of ()
  ;; By an idle image and a restart's, whichever buffer is captured first.
  (pcase-dolist (`(,write . ,last) (list (cons (lambda () (plist-get (romacs-checkpoint-now) :file)) "rct-notes")
                                         (cons (lambda () (plist-get (romacs-checkpoint-now) :file)) "rct-typed")
                                         (cons #'warm-restart-write "rct-notes") (cons #'warm-restart-write "rct-typed")))
    (rct--with
      (let* ((warm-restart-directory rct-root) (notes (rct--text "rct-notes" "a note, ")) (view (rct--view "rct-typed" "typed"))
             (desktop-buffer-mode-handlers (cons (cons 'rct-view-mode #'ignore) desktop-buffer-mode-handlers))
             (add (lambda (text) (with-current-buffer notes (goto-char (point-max)) (insert text))))
             (part (lambda () (funcall add (propertize "PARTSECRET" 'romacs-secret t)) nil))
             (warm-restart-image-part-functions (list part)))
        (with-current-buffer view
          (setq-local desktop-save-buffer
                      (lambda (_)
                        (with-current-buffer notes
                          (with-silent-modifications (put-text-property 1 2 'romacs-secret t)))
                        (list :page 1))))
        (bury-buffer last)
        (let ((file (funcall write)))
          (should (rcs--holds-as-recorded-p file))
          (should-not (string-search "PARTSECRET" (rct--bytes file)))
          (should-not (string-search "a note" (rct--bytes file)))
          (should (string-search "* note" (rct--bytes file))))))))

;; A restart's plan is made before a question is answered.
(ert-deftest romacs-checkpoint-session-what-is-left-out-since-the-plan-stays-out ()
  (rct--with
    (let ((notes (rct--text "rct-notes" "a note")) (warm-restart-directory rct-root))
      (let ((plan (warm-restart-plan)))
        (with-current-buffer notes (setq warm-restart-left-out "decrypted since"))
        (should-not (string-search "a note" (rct--bytes (warm-restart-write plan))))))))

(ert-deftest romacs-checkpoint-session-a-text-that-never-stands-still-stops-the-image ()
  (rct--with
    (let ((notes (rct--text "rct-notes" "a note")) (image (plist-get (romacs-checkpoint-now) :file)) (bytes nil))
      (setq bytes (rct--bytes image))
      (with-current-buffer notes (insert ", more"))
      (cl-letf* ((capture (symbol-function 'warm-restart--capture))
                 ((symbol-function 'warm-restart--capture)
                  (lambda (entry) (prog1 (funcall capture entry) (with-current-buffer notes (insert "!"))))))
        (should-error (romacs-checkpoint-now)))
      (should (equal (rct--bytes image) bytes)))))

;; A restart whose successor never came: nobody told this session to go
;; on from it, whatever it was written for.
(ert-deftest romacs-checkpoint-session-an-abandoned-restart-is-a-crash ()
  (rct--with
    (let* ((warm-restart-directory rct-root) (kill-ring '("COPIED")) (register-alist '((?a . "REGISTERED"))) taken
           (warm-restart-image-part-functions (list (lambda () (cons 'rcs--take-part '(:live "file"))))))
      (cl-letf (((symbol-function 'rcs--take-part)
                 (lambda (_ done) (push warm-restart-part-left taken) (funcall done)))
                ((symbol-function 'romacs-checkpoint--file-status) (lambda (file) (and (equal file (rct--dead-image)) 'dead))))
        (dolist (told '(nil t))
          (rct--text "rct-notes" "a note")
          (setq kill-ring '("COPIED") register-alist '((?a . "REGISTERED")))
          (let ((image (warm-restart-write nil (rct--dead-image))))
            (setq kill-ring nil register-alist nil warm-restart-last-report nil taken nil)
            (rcs--forget "rct-notes")
            (if told (progn (warm-restart-restore-image image t) (rcs--settle)) (rcs--start)))
          (should (equal (list kill-ring register-alist taken) (if told '(("COPIED") ((?a . "REGISTERED")) (nil)) '(nil nil (t)))))
          (should (equal (rcs--string "rct-notes") "a note"))
          (rcs--forget "rct-notes"))))))

;; Nobody restarted after all: it is this session's image as any other.
(ert-deftest romacs-checkpoint-session-a-confirmed-end-deletes-a-restarts-image ()
  (rct--with
    (let ((warm-restart-directory rct-root) (romacs-checkpoint--exit-confirmed t))
      (rct--text "rct-notes" "a note")
      (let ((image (warm-restart-write)))
        (should (equal (rct--own) image))
        (romacs-checkpoint--at-exit)
        (should-not (file-exists-p image))))))

;; A field may show stars for what its text holds, in a file's buffer too.
(ert-deftest romacs-checkpoint-session-a-form-over-a-file-is-kept-out ()
  (rct--with
    (let ((warm-restart-directory rct-root))
      (with-current-buffer (find-file-noselect (rct--file "form.txt" "disk
"))
        (add-hook 'before-change-functions #'widget-before-change nil t)
        (let ((inhibit-modification-hooks t)) (insert "FIELDPASSWORD"))
        (make-indirect-buffer (current-buffer) "rct-form-view"))
      (dolist (file (list (plist-get (romacs-checkpoint-now) :file) (warm-restart-write)))
        (should-not (string-search "FIELDPASSWORD" (rct--bytes file)))))))

(ert-deftest romacs-checkpoint-session-an-idle-image-has-no-undo-of-a-saved-file ()
  (rct--with
    (let ((warm-restart-directory rct-root))
      (with-current-buffer (find-file-noselect (rct--file "saved.txt" "DELETEDTEXT and more
"))
        (buffer-enable-undo)
        (delete-region 1 12)
        (let ((inhibit-message t)) (save-buffer)))
      (should-not (string-search "DELETEDTEXT" (rct--bytes (plist-get (romacs-checkpoint-now) :file))))
      (should (string-search "DELETEDTEXT" (rct--bytes (warm-restart-write)))))))

(ert-deftest romacs-checkpoint-session-a-saved-file-deleted-since-is-captured ()
  (rct--with
    (let ((file (rct--file "saved.txt" "ONLYCOPY
")))
      (find-file-noselect file)
      (should-not (string-search "ONLYCOPY" (rct--bytes (plist-get (romacs-checkpoint-now) :file))))
      (delete-file file)
      (let ((noninteractive nil))
        (should (memq (plist-get (romacs-checkpoint-now t) :status) '(writing written)))
        (romacs-checkpoint--collect t))
      (should (string-search "ONLYCOPY" (rct--bytes (rct--own)))))))

(ert-deftest romacs-checkpoint-session-a-moved-point-reads-no-text ()
  (rct--with
    (let ((hashed nil) (notes (rct--text "rct-notes" "a note")))
      (cl-letf* ((hash (symbol-function 'buffer-hash))
                 ((symbol-function 'buffer-hash)
                  (lambda (&optional buffer) (push (buffer-name buffer) hashed) (funcall hash buffer))))
        (romacs-checkpoint-now)
        (should (member "rct-notes" hashed))
        (setq hashed nil)
        (with-current-buffer notes (goto-char 2) (push-mark 3 t t) (put-text-property 1 2 'face 'bold))
        (romacs-checkpoint-now)
        (should-not hashed))
      (let ((record (cl-find "rct-notes" (rct--records (rct--own)) :key (lambda (r) (plist-get r :name)) :test #'equal)))
        (should (equal (list (plist-get record :point) (plist-get record :mark)) '(2 3)))))))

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
