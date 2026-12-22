;;; warm-restart-remote-tests.el --- A restart asks no remote host -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)

(defvar romacs-server-name)

(defconst wrr--host "/wrr-far:host:")
(defvar wrr--asked nil "What the host was asked, newest first.")
(defvar wrr--answer nil "Called with an operation the host is asked; nil fails it.")

(defun wrr--far-p (name) (and (stringp name) (string-prefix-p wrr--host name)))

(defun wrr--ask (operation args)
  (push (cons operation args) wrr--asked)
  (if wrr--answer (funcall wrr--answer operation args)
    (error "Host unreachable: %s" operation)))

(defun wrr--handler (operation &rest args)
  "A remote host's files, as romacs-remote.el names them: a local absolute
name asked from a remote directory is one of the host's.  What a name
alone answers is answered; all else asks the host."
  (pcase operation
    ('file-remote-p (and (wrr--far-p (car args)) wrr--host))
    ('expand-file-name
     (pcase-let ((`(,name ,directory) (list (car args) (or (cadr args) default-directory))))
       (cond ((string-search "~" name) (wrr--ask operation args))
             ((wrr--far-p name) name)
             ((file-name-absolute-p name) (concat wrr--host name))
             (t (concat directory name)))))
    ((or 'file-name-directory 'file-name-nondirectory 'file-name-as-directory 'directory-file-name
         'file-name-sans-versions 'lock-file 'unlock-file 'make-lock-file-name)
     (let ((inhibit-file-name-handlers (cons #'wrr--handler inhibit-file-name-handlers))
           (inhibit-file-name-operation operation))
       (apply operation args)))
    (_ (wrr--ask operation args))))

(defun wrr--visit (name file text)
  "A buffer NAME visiting FILE unmodified, holding TEXT."
  (with-current-buffer (generate-new-buffer name)
    (insert text)
    (setq buffer-file-name file buffer-file-truename file default-directory (concat wrr--host "/d/"))
    (set-buffer-modified-p nil)
    (current-buffer)))

(defmacro wrr--with (buffers &rest body)
  "Run BODY with a host, a private image directory and BUFFERS, killed after."
  (declare (indent 1))
  `(let* ((root (file-name-as-directory (make-temp-file "wr-remote-" t)))
          (warm-restart-directory (expand-file-name "images/" root))
          (romacs-checkpoint-directory (expand-file-name "checkpoints/" root))
          (process-environment (cons (concat "XDG_STATE_HOME=" root) process-environment))
          (file-name-handler-alist (list (cons "\\`/wrr-far:" #'wrr--handler)))
          (wrr--asked nil) (wrr--answer nil) ,@buffers)
     (unwind-protect (progn ,@body)
       (dolist (buffer (list ,@(mapcar #'car buffers)))
         (when (buffer-live-p buffer)
           ;; Its lock is let go where `~/' is this machine's.
           (with-current-buffer buffer (setq default-directory "/") (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory root t))))

(defun wrr--record (image name)
  (cl-find name (plist-get (car (warm-restart--read image)) :buffers)
           :key (lambda (record) (plist-get record :name)) :test #'equal))

(defun wrr--there-p (file) (let ((default-directory "/")) (file-exists-p file)))

(ert-deftest warm-restart-a-planned-write-asks-no-remote-host ()
  (wrr--with ((clean (wrr--visit "wrr-clean" (concat wrr--host "/d/clean") "far text"))
              (edited (wrr--visit "wrr-edited" (concat wrr--host "/d/edited") "far text")))
    (with-current-buffer edited (insert "typed "))
    (let* ((image (warm-restart-write)) (record (wrr--record image "wrr-clean")))
      (should-not wrr--asked)
      ;; The host has the unmodified file; it is visited again.
      (should (equal (plist-get record :file) (concat wrr--host "/d/clean")))
      (should (equal (plist-get record :directory) (concat wrr--host "/d/")))
      (should-not (plist-get record :blob))
      (should (plist-get (wrr--record image "wrr-edited") :blob)))))

(ert-deftest warm-restart-a-remote-view-is-given-the-local-image-directory ()
  (wrr--with ((view (generate-new-buffer "wrr-view")))
    (let ((desktop-buffer-mode-handlers '((wrr-view-mode . ignore))) directory)
      (with-current-buffer view
        (setq major-mode 'wrr-view-mode default-directory (concat wrr--host "/d/"))
        (setq-local desktop-save-buffer (lambda (dir) (setq directory dir) nil)))
      (warm-restart-write)
      (should-not wrr--asked)
      (should (equal directory warm-restart-directory)))))

(ert-deftest warm-restart-a-local-file-in-a-remote-directory-asks-no-host ()
  (wrr--with ((gone (wrr--visit "wrr-gone" (expand-file-name "gone" root) "local text"))
              (edited (let ((file (expand-file-name "edited" root)))
                        (write-region "local text" nil file nil 'silent)
                        (find-file-noselect file))))
    (with-current-buffer edited
      (insert "typed ")
      (setq default-directory (concat wrr--host "/d/")))
    (let ((image (warm-restart-write)))
      (should-not wrr--asked)
      (should (plist-get (wrr--record image "wrr-gone") :blob))
      (should (plist-get (wrr--record image "edited") :disk-meta)))))

(ert-deftest warm-restart-no-edit-is-lost-to-a-remote-file ()
  ;; A handler that waits lets timers and output in: an edit made then
  ;; in a saved file's buffer, already captured by its name, would be in
  ;; no image.
  (wrr--with ((saved (let ((file (expand-file-name "saved" root)))
                       (write-region "saved text" nil file nil 'silent)
                       (find-file-noselect file)))
              (clean (wrr--visit "wrr-clean" (concat wrr--host "/d/clean") "far text")))
    (bury-buffer clean)
    (let* ((wrr--answer (lambda (&rest _) (accept-process-output nil 0.05) t))
           (timer (run-at-time 0 nil (lambda () (with-current-buffer saved (insert "LATER ")))))
           (image (warm-restart-write)))
      (cancel-timer timer)
      (should (or (not (buffer-modified-p saved))
                  (with-temp-buffer
                    (insert-file-contents-literally image)
                    (search-forward "LATER" nil t)))))))

(ert-deftest warm-restart-from-a-remote-buffer-stays-local ()
  (wrr--with ((clean (wrr--visit "wrr-clean" (concat wrr--host "/d/clean") "far text"))
              (draft (generate-new-buffer "wrr-draft")))
    (with-current-buffer draft (text-mode) (insert "typed"))
    (with-current-buffer clean
      (let ((romacs-checkpoint--file nil) (romacs-checkpoint--last-signature nil) image directory)
        (let ((file (plist-get (romacs-checkpoint-now) :file)))
          (should (string-prefix-p root file))
          (should (wrr--there-p file))
          (romacs-checkpoint--clear)
          (should-not (wrr--there-p file)))
        (cl-letf (((symbol-function 'romacs-restart--spawn)
                   (lambda (file)
                     (setq image file directory (plist-get (wrr--record file "wrr-clean") :directory))
                     (error "Not started"))))
          (should-error (romacs-restart t)))
        (should (string-prefix-p root image))
        (should (equal directory default-directory))
        (let ((warm-restart--request nil))
          (unwind-protect
              (progn (warm-restart-request)
                     (warm-restart--request-check warm-restart--request)
                     (should (memq (plist-get warm-restart-last-result :status) '(scheduled deferred))))
            (warm-restart-cancel)))
        (should-not wrr--asked)
        (should (eq (current-buffer) clean))))))

;; The write is native, and so is Romacs's own remote file handler.
(ert-deftest warm-restart-an-image-from-a-native-remote-buffer-is-a-local-file ()
  (require 'romacs-remote)
  (let* ((root (file-name-as-directory (make-temp-file "wr-remote-" t)))
         (warm-restart-directory (expand-file-name "images/" root)))
    (unwind-protect
        (let ((image (with-temp-buffer
                       (setq default-directory "/mock:local:/")
                       (warm-restart-write))))
          (should (string-prefix-p root image))
          (should (file-exists-p image)))
      (delete-directory root t))))

(ert-deftest warm-restart-of-a-server-from-a-remote-buffer-stays-local ()
  (wrr--with ((clean (wrr--visit "wrr-clean" (concat wrr--host "/d/clean") "far text")))
    (let ((romacs-server-name "wrr-server") pending plan)
      (with-current-buffer clean
        (cl-letf (((symbol-function 'romacs-restart--supervise)
                   (lambda (file _)
                     (setq plan file pending (warm-restart--pending-image "wrr-server"))
                     (error "Not started"))))
          (should-error (romacs-restart t))))
      (should-not wrr--asked)
      (should (string-prefix-p root plan))
      (should (string-prefix-p root pending))
      ;; The record is withdrawn with the restart.
      (should-not (directory-files warm-restart-directory nil "\\`pending-")))))

(ert-deftest warm-restart-a-local-file-behind-a-handler-is-asked-about ()
  (wrr--with ((packed (generate-new-buffer "wrr-packed")))
    (let* ((file (expand-file-name "packed.wrr" root)) asked
           (near (lambda (operation &rest args)
                   (when (eq operation 'file-exists-p) (push (car args) asked))
                   (let ((inhibit-file-name-handlers (mapcar #'cdr file-name-handler-alist))
                         (inhibit-file-name-operation operation))
                     (apply operation args)))))
      (push (cons "\\.wrr\\'" near) file-name-handler-alist)
      (with-current-buffer packed
        (insert "unpacked")
        (setq buffer-file-name file buffer-file-truename file)
        (set-buffer-modified-p nil))
      (let ((image (warm-restart-write)))
        (should (member file asked))
        (should (plist-get (wrr--record image "wrr-packed") :blob))))))

(ert-deftest warm-restart-the-report-names-a-remote-file-not-there-at-the-restore ()
  ;; Gone, then on a host that does not answer.
  (dolist (answer (list (lambda (operation args) (and (eq operation 'file-truename) (car args))) nil))
    (wrr--with ((clean (wrr--visit "wrr-clean" (concat wrr--host "/d/clean") "far text")))
      (let ((image (let ((wrr--answer #'always)) (warm-restart-write)))
            (warm-restart-last-report nil) (wrr--answer answer))
        (kill-buffer clean)
        (warm-restart-restore-image image)
        (should wrr--asked)
        (should-not (get-buffer "wrr-clean"))
        (should (equal (mapcar (lambda (problem) (plist-get problem :buffer))
                               (plist-get warm-restart-last-report :problems))
                       '("wrr-clean")))
        (save-window-excursion (warm-restart-report))
        (with-current-buffer "*Warm Restart*"
          (should (string-search "wrr-clean" (buffer-string))))
        (kill-buffer "*Warm Restart*")))))

;; The windows are laid out before the buffers none shows are back, so a
;; remote one may be current while a local file comes back.
(defun wrr--local-image (root)
  "The image of a saved and an edited file under ROOT, their buffers killed,
and a register in the first."
  (let ((buffers (cl-loop for name in '("wrr-saved" "wrr-edited")
                          for file = (expand-file-name name root)
                          do (write-region (concat name " text") nil file nil 'silent)
                          collect (find-file-noselect file))))
    (with-current-buffer (cadr buffers) (insert "typed "))
    (let ((register-alist (list (cons ?w (with-current-buffer (car buffers) (copy-marker 3))))))
      (prog1 (warm-restart-write)
        (dolist (buffer buffers)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(defun wrr--back (root)
  "What the buffers of `wrr--local-image' in ROOT hold, killing them."
  (cl-loop for name in '("wrr-saved" "wrr-edited")
           for buffer = (get-buffer name)
           collect (and buffer (with-current-buffer buffer
                                 (should (equal buffer-file-name (expand-file-name name root)))
                                 (prog1 (buffer-string)
                                   (setq default-directory "/") (set-buffer-modified-p nil) (kill-buffer))))))

(ert-deftest warm-restart-local-files-come-back-from-a-remote-buffer ()
  (wrr--with ((shown (generate-new-buffer "wrr-shown")))
    (let ((register-alist nil) (image (wrr--local-image root)))
      (with-current-buffer shown
        (setq default-directory (concat wrr--host "/d/"))
        (warm-restart-restore-image image)
        (should (markerp (get-register ?w))))
      (should-not wrr--asked)
      (should (equal (plist-get warm-restart-last-report :problems) nil))
      (should-not (wrr--there-p image))
      (should (equal (wrr--back root) '("wrr-saved text" "typed wrr-edited text"))))))

(ert-deftest warm-restart-later-steps-in-a-remote-window-ask-no-host ()
  (wrr--with ((shown (generate-new-buffer "wrr-shown")))
    (save-window-excursion
      (let ((register-alist nil) (warm-restart-last-report nil) (warm-restart--operation 'restore)
            (image (wrr--local-image root)))
        (with-current-buffer shown (setq default-directory (concat wrr--host "/d/")))
        (cl-letf (((symbol-function 'warm-restart--lay-out)
                   (lambda (&rest _) (switch-to-buffer shown) nil)))
          (warm-restart--restore-later image)
          (with-timeout (10) (while (not warm-restart-last-report) (accept-process-output nil 0.01))))
        (should-not wrr--asked)
        (should warm-restart-last-report)
        (should (equal (plist-get warm-restart-last-report :problems) nil))
        (should-not (wrr--there-p image))
        (should (markerp (get-register ?w)))
        (should (equal (wrr--back root) '("wrr-saved text" "typed wrr-edited text")))))))

(ert-deftest warm-restart-a-recovery-from-a-remote-buffer-stays-local ()
  (wrr--with ((shown (generate-new-buffer "wrr-shown")) (draft (generate-new-buffer "wrr-draft")))
    (with-current-buffer draft (text-mode) (insert "typed"))
    (let* ((own (plist-get (romacs-checkpoint-now) :file)) (file (concat (file-name-directory own) "checkpoint-1-1.image")))
      ;; As if it were another process's, and that gone.
      (rename-file own file)
      (romacs-checkpoint--clear)
      (cl-letf (((symbol-function 'romacs-checkpoint--file-status) (lambda (_) 'dead)))
        (with-current-buffer draft (set-buffer-modified-p nil))
        (kill-buffer draft)
        (with-current-buffer shown
          (setq default-directory (concat wrr--host "/d/"))
          (should (equal (romacs-checkpoint-stale) (list file)))
          (should (plist-get (car (romacs-checkpoint-recover)) :ok))
          (should-not wrr--asked)
          (should (equal (with-current-buffer "wrr-draft" (buffer-string)) "typed"))
          (setq draft (get-buffer "wrr-draft"))
          (romacs-checkpoint-now)
          (should (= (romacs-checkpoint-discard) 1))
          (should-not (romacs-checkpoint-stale))
          (should-not wrr--asked))))))

;;; warm-restart-remote-tests.el ends here
