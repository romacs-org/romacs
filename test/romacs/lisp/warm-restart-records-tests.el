;;; warm-restart-records-tests.el --- An image holds the user's work, not settings -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The new session's init and mode hooks decide how a restored buffer
;; behaves; the image says which buffer, its text and where the user was.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'recentf)
(require 'warm-restart)

(defvar savehist-additional-variables)
(defvar romacs-progress-state)
(defvar warm-restart-records-tests--setting nil)
(defvar warm-restart-records-tests--note nil "What the test package keeps for its buffer.")

(define-derived-mode warm-restart-records-tests-old-mode text-mode "Old")
(define-derived-mode warm-restart-records-tests-new-mode text-mode "New")

(defun warm-restart-records-tests--kill (name)
  (when-let* ((buffer (get-buffer name)))
    (with-current-buffer buffer (set-buffer-modified-p nil))
    (kill-buffer buffer)))

(defmacro warm-restart-records-tests--with (names &rest body)
  "Run BODY with an image directory `dir' of its own, then kill NAMES."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "romacs-wr-records-" t))
          (warm-restart-directory (expand-file-name "images/" dir))
          (process-environment (cons (concat "XDG_STATE_HOME=" dir) process-environment))
          (romacs-progress-state nil))
     (unwind-protect (progn ,@body)
       (mapc #'warm-restart-records-tests--kill ,names)
       (delete-directory dir t))))

(defun warm-restart-records-tests--restart (names &optional unseen)
  "Write this session's image, end the buffers NAMES, and restore it, waking
each buffer after when UNSEEN; the report."
  (let ((image (warm-restart-write)))
    (mapc #'warm-restart-records-tests--kill names)
    (let ((report (let ((warm-restart--defer unseen)) (warm-restart-restore-image image))))
      (when unseen (mapc (lambda (name) (warm-restart--wake (get-buffer name))) names))
      report)))

(ert-deftest warm-restart-records-a-files-mode-is-the-new-sessions ()
  ;; Its name maps to another mode now, and one picked by hand goes too.
  (dolist (unseen '(nil t))
    (dolist (edited '(nil t))
      (warm-restart-records-tests--with '("a.wrrec" "b.wrrec")
        (let ((auto-mode-alist (cons '("\\.wrrec\\'" . warm-restart-records-tests-old-mode) auto-mode-alist)))
          (dolist (name '("a.wrrec" "b.wrrec"))
            (write-region "on disk\n" nil (expand-file-name name dir) nil 'silent)
            (find-file-noselect (expand-file-name name dir)))
          (with-current-buffer "b.wrrec" (prog-mode))
          (when edited (dolist (name '("a.wrrec" "b.wrrec")) (with-current-buffer name (insert "typed ")))))
        (let* ((auto-mode-alist (cons '("\\.wrrec\\'" . warm-restart-records-tests-new-mode) auto-mode-alist))
               (report (warm-restart-records-tests--restart '("a.wrrec" "b.wrrec") unseen)))
          (should-not (plist-get report :problems))
          (dolist (name '("a.wrrec" "b.wrrec"))
            (with-current-buffer name
              (should (eq major-mode 'warm-restart-records-tests-new-mode))
              (should (equal (buffer-string) (if edited "typed on disk\n" "on disk\n")))
              (should (eq (buffer-modified-p) edited)))))))))

(ert-deftest warm-restart-records-a-binary-file-keeps-its-files-mode ()
  ;; Its buffer is unibyte, as one visited literally is, which has none.
  (dolist (unseen '(nil t))
    (dolist (edited '(nil t))
      (warm-restart-records-tests--with '("pic.wrbin" "raw.wrbin")
        (let ((auto-mode-alist (cons '("\\.wrbin\\'" . warm-restart-records-tests-new-mode) auto-mode-alist))
              (file-coding-system-alist (cons '("\\.wrbin\\'" . no-conversion) file-coding-system-alist))
              (bytes (unibyte-string 137 80 200 10)))
          (dolist (name '("pic.wrbin" "raw.wrbin"))
            (let ((coding-system-for-write 'no-conversion))
              (write-region bytes nil (expand-file-name name dir) nil 'silent)))
          (find-file-noselect (expand-file-name "pic.wrbin" dir))
          (find-file-noselect (expand-file-name "raw.wrbin" dir) nil t)
          (when edited (dolist (name '("pic.wrbin" "raw.wrbin")) (with-current-buffer name (insert "x"))))
          (should-not (plist-get (warm-restart-records-tests--restart '("pic.wrbin" "raw.wrbin") unseen) :problems))
          (pcase-dolist (`(,name ,mode ,literal) '(("pic.wrbin" warm-restart-records-tests-new-mode nil)
                                                   ("raw.wrbin" fundamental-mode t)))
            (with-current-buffer name
              (should (eq major-mode mode))
              (should (eq (bound-and-true-p find-file-literally) literal))
              (should-not enable-multibyte-characters)
              (should (equal (buffer-string) (if edited (concat "x" bytes) bytes))))))))))

(defun warm-restart-records-tests--settings (fresh)
  "Check that no setting comes back from an image of kind FRESH, of a
file or of a buffer without one."
  (warm-restart-records-tests--with '("set.txt" "wr-set-notes")
    (let ((file (expand-file-name "set.txt" dir)))
      (write-region "on disk\n" nil file nil 'silent)
      (dolist (buffer (list (find-file-noselect file) (get-buffer-create "wr-set-notes")))
        (with-current-buffer buffer
          (text-mode)
          (insert "typed ")
          (setq-local fill-column 99 tab-width 3)
          (visual-line-mode 1)))
      (let ((warm-restart-fresh fresh))
        (warm-restart-records-tests--restart '("set.txt" "wr-set-notes")))
      (dolist (name '("set.txt" "wr-set-notes"))
        (with-current-buffer name
          (should (string-prefix-p "typed " (buffer-string)))
          (should-not visual-line-mode)
          (should (= fill-column (default-value 'fill-column)))
          (should (= tab-width (default-value 'tab-width))))))))

(ert-deftest warm-restart-records-settings-are-the-new-sessions ()
  (warm-restart-records-tests--settings nil))

(ert-deftest warm-restart-records-a-reset-carries-no-settings ()
  (dolist (fresh '(buffers unsaved))
    (warm-restart-records-tests--settings fresh)))

(ert-deftest warm-restart-records-variables-are-the-new-sessions ()
  ;; What savehist saves is savehist's, and recentf's list recentf's.
  (warm-restart-records-tests--with nil
    (let ((savehist-additional-variables '(warm-restart-records-tests--setting))
          (warm-restart-records-tests--setting "old") (minibuffer-history '("old")) (recentf-list '("/old")))
      (let ((image (warm-restart-write)))
        (with-temp-buffer
          (insert-file-contents-literally image)
          (should-not (search-forward "\"old\"" nil t)))
        (setq warm-restart-records-tests--setting "new" minibuffer-history '("new") recentf-list '("/new"))
        (warm-restart-restore-image image))
      (should (equal warm-restart-records-tests--setting "new"))
      (should (equal minibuffer-history '("new")))
      (should (equal recentf-list '("/new"))))))

(ert-deftest warm-restart-records-a-restore-reorders-no-recent-file ()
  ;; A file brought back is not one just opened: recentf's list, which its
  ;; own file kept, stays, with a file closed since still first.
  (dolist (unseen '(nil t))
    (warm-restart-records-tests--with '("recent.txt")
      (let* ((file (expand-file-name "recent.txt" dir)) (find-file-hook '(recentf-track-opened-file))
             (name (recentf-expand-file-name file)) (recentf-list (list "/closed-later" name "/older")))
        (write-region "seen" nil file nil 'silent)
        (let ((recentf-list nil))
          (find-file-noselect file)
          (should (equal recentf-list (list name))))
        (warm-restart-records-tests--restart '("recent.txt") unseen)
        (should (equal recentf-list (list "/closed-later" name "/older")))))))

(ert-deftest warm-restart-records-recentf-first-loaded-by-a-restore-is-whole ()
  ;; A restored file's own hook may be what loads recentf and its saved list.
  (warm-restart-records-tests--with '("loads.txt")
    (let ((file (expand-file-name "loads.txt" dir)) (saved (expand-file-name "recentf" dir)))
      (write-region "seen" nil file nil 'silent)
      (with-temp-file saved (insert "(setq recentf-list '(\"/one\" \"/two\"))"))
      (with-temp-buffer
        (call-process
         (expand-file-name invocation-name invocation-directory) nil t nil "-Q" "--batch"
         "-L" (file-name-directory (locate-library "warm-restart")) "--eval"
         (format "%S"
                 `(progn
                    (require 'warm-restart)
                    (setq warm-restart-directory ,(expand-file-name "images/" dir) make-backup-files nil)
                    (find-file-noselect ,file)
                    (let ((image (warm-restart-write)))
                      (kill-buffer "loads.txt")
                      (add-hook 'find-file-hook
                                (lambda ()
                                  (setq recentf-save-file ,saved recentf-auto-cleanup 'never)
                                  (load ,(locate-library "recentf") nil t)
                                  (recentf-mode 1)))
                      (warm-restart-restore-image image))
                    (princ (format "LIST %S\n" (and (boundp 'recentf-list) recentf-list))))))
        (goto-char (point-min))
        (should (search-forward "LIST (\"/one\" \"/two\")" nil t))))))

(ert-deftest warm-restart-records-a-buffer-keeps-its-coding ()
  ;; What a save would write is the buffer's, visiting a file or not.
  (dolist (unseen '(nil t))
    (warm-restart-records-tests--with '("wr-view" "wr-base" "wr-dos" "wr-unset")
      (with-current-buffer (get-buffer-create "wr-dos")
        (insert "two\nlines\n")
        (set-buffer-file-coding-system 'utf-8-dos))
      (with-current-buffer (get-buffer-create "wr-unset")
        (insert "text")
        (setq buffer-file-coding-system nil))
      ;; A second view of a buffer's text saves as it says itself.
      (with-current-buffer (get-buffer-create "wr-base")
        (insert "shared\n")
        (set-buffer-file-coding-system 'utf-8-unix))
      (with-current-buffer (make-indirect-buffer "wr-base" "wr-view" t)
        (set-buffer-file-coding-system 'utf-8-dos))
      (warm-restart-records-tests--restart '("wr-view" "wr-base" "wr-dos" "wr-unset") unseen)
      (should (eq (buffer-local-value 'buffer-file-coding-system (get-buffer "wr-base")) 'utf-8-unix))
      (should (buffer-base-buffer (get-buffer "wr-view")))
      (should (eq (buffer-local-value 'buffer-file-coding-system (get-buffer "wr-view")) 'utf-8-dos))
      (should (eq (buffer-local-value 'buffer-file-coding-system (get-buffer "wr-dos")) 'utf-8-dos))
      (should-not (buffer-local-value 'buffer-file-coding-system (get-buffer "wr-unset"))))))

(ert-deftest warm-restart-records-an-undefined-mode-is-text-and-named ()
  ;; The new session has no such mode: its text comes back plain, the
  ;; report says so, no library is loaded for it, and the image goes.
  (warm-restart-records-tests--with '("wr-gone-mode")
    (let ((library (expand-file-name "wr-records-gone.el" dir)) (load-path (cons dir load-path)))
      (with-temp-file library
        (insert "(define-derived-mode wr-records-gone-mode text-mode \"Gone\")\n(provide 'wr-records-gone)\n"))
      (load library nil t)
      (with-current-buffer (get-buffer-create "wr-gone-mode") (funcall 'wr-records-gone-mode) (insert "kept"))
      (let ((image (warm-restart-write)))
        (warm-restart-records-tests--kill "wr-gone-mode")
        (fmakunbound 'wr-records-gone-mode)
        (setq features (delq 'wr-records-gone features))
        (let ((report (warm-restart-restore-image image)))
          (should-not (featurep 'wr-records-gone))
          (with-current-buffer "wr-gone-mode"
            (should (eq major-mode 'fundamental-mode))
            (should (equal (buffer-string) "kept")))
          (should (cl-some (lambda (p) (and (equal (plist-get p :buffer) "wr-gone-mode")
                                            (string-search "wr-records-gone-mode" (plist-get p :reason))))
                           (plist-get report :problems)))
          (should-not (file-exists-p (plist-get report :file))))))))

(ert-deftest warm-restart-records-an-older-images-settings-are-ignored ()
  (warm-restart-records-tests--with '("wr-older")
    (let ((image (expand-file-name "older.image" dir)) (stage (get-buffer-create " wr-older-stage"))
          (minibuffer-history '("new")) (warm-restart-records-tests--setting "new"))
      (with-current-buffer stage (insert "text"))
      (romacs--session-image-settle (romacs--session-image-write
       image
       (warm-restart--print
        (list :schema warm-restart--schema :transcripts t
              :buffers (list (list :id "o" :name "wr-older" :strategy 'text :mode 'text-mode :library "no-such-library"
                                   :directory "/" :point 3 :modified t :blob 0
                                   :hash (with-current-buffer stage (buffer-hash)) :size (buffer-size stage)
                                   :minor-modes '(visual-line-mode) :locals '((fill-column . 99) (truncate-lines . t)
                                                                            (buffer-file-coding-system . utf-8-dos))))
              :histories '((minibuffer-history "old")) :globals '((warm-restart-records-tests--setting . "old"))))
       (list stage)) 30)
      (kill-buffer stage)
      (should-not (plist-get (warm-restart-restore-image image) :problems))
      (should (equal minibuffer-history '("new")))
      (should (equal warm-restart-records-tests--setting "new"))
      (with-current-buffer "wr-older"
        (should (eq major-mode 'text-mode))
        (should (= (point) 3))
        (should (eq buffer-file-coding-system 'utf-8-dos))
        (should-not visual-line-mode)
        (should-not (local-variable-p 'fill-column))
        (should-not (local-variable-p 'truncate-lines))))))

(define-minor-mode warm-restart-records-tests-package-mode "A package's mode, with a desktop handler.")

(ert-deftest warm-restart-records-a-packages-own-data-comes-back ()
  ;; A package that makes `desktop-locals-to-save' local says what of its
  ;; buffer is data: the variables it adds and its modes with a handler.
  (let ((desktop-minor-mode-handlers
         (cons (cons 'warm-restart-records-tests-package-mode
                     (lambda (locals)
                       (warm-restart-records-tests-package-mode 1)
                       (setq-local warm-restart-records-tests--setting
                                   (alist-get 'warm-restart-records-tests--note locals))))
               desktop-minor-mode-handlers)))
    (warm-restart-records-tests--with '("wr-package")
      (with-current-buffer (get-buffer-create "wr-package")
        (text-mode)
        (insert "draft")
        (setq-local warm-restart-records-tests--note "for whom" fill-column 99)
        (setq-local desktop-locals-to-save (cons 'warm-restart-records-tests--note desktop-locals-to-save))
        (warm-restart-records-tests-package-mode 1)
        (visual-line-mode 1))
      ;; Twice: the restored buffer still says what is its package's.
      (dotimes (_ 2)
        (warm-restart-records-tests--restart '("wr-package"))
        (with-current-buffer "wr-package"
          (should warm-restart-records-tests-package-mode)
          (should (equal warm-restart-records-tests--note "for whom"))
          (should (equal warm-restart-records-tests--setting "for whom"))
          (should-not visual-line-mode)
          (should-not (local-variable-p 'fill-column)))))))

;; Both files are missing at the restart.  One was read, its directory renamed
;; (which clears its time) and then deleted: its buffer holds the one copy.
;; The other was never saved, its text its package's elsewhere.
(ert-deftest warm-restart-records-a-file-gone-is-unsaved-unless-kept-elsewhere ()
  (dolist (unseen '(nil t))
    (warm-restart-records-tests--with '("gone.wr" "wr-done")
      (let ((gone (expand-file-name "gone.wr" dir)))
        (write-region "read\n" nil gone nil 'silent)
        (with-current-buffer (find-file-noselect gone) (clear-visited-file-modtime))
        (delete-file gone))
      (with-current-buffer (find-file-noselect (expand-file-name "never.wr" dir))
        (insert "done")
        (set-buffer-modified-p nil)
        (setq-local desktop-locals-to-save (cons 'warm-restart-text-elsewhere desktop-locals-to-save)
                    warm-restart-text-elsewhere (buffer-hash))
        (rename-buffer "wr-done" t))
      (dotimes (_ 2)
        (should-not (plist-get (warm-restart-records-tests--restart '("gone.wr" "wr-done") unseen) :problems))
        (dolist (want '(("gone.wr" "gone.wr" "read\n" t) ("wr-done" "never.wr" "done" nil)))
          (with-current-buffer (car want)
            (should (equal (cdr want) (list (file-name-nondirectory buffer-file-name)
                                            (buffer-string) (buffer-modified-p))))))))))

(provide 'warm-restart-records-tests)
;;; warm-restart-records-tests.el ends here
