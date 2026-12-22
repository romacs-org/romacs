;;; warm-restart-destination-tests.el --- Where carried text may go -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A restore finds buffers somebody else made: it neither writes over the
;; file one visits nor kills one it did not make.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)

(defvar desktop-buffer-mode-handlers)

(defmacro warm-restart-destination-tests--with (&rest body)
  "Run BODY with directories of its own, then kill what buffers it made."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "romacs-wr-destination-" t))
          (warm-restart-directory (expand-file-name "images/" dir))
          (romacs-checkpoint-directory (expand-file-name "checkpoints/" dir))
          (romacs-checkpoint--owner-pid nil) (romacs-checkpoint--file nil)
          (romacs-checkpoint--last-signature nil) (romacs-checkpoint--last-ids nil)
          (romacs-progress-state nil) (before (buffer-list)))
     (unwind-protect (progn ,@body)
       (dolist (buffer (seq-difference (buffer-list) before #'eq))
         (when (buffer-live-p buffer)
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory dir t))))

(defun warm-restart-destination-tests--typed (name text)
  "A buffer NAME visiting no file, holding TEXT typed in it."
  (with-current-buffer (generate-new-buffer name) (text-mode) (insert text) (current-buffer)))

(defun warm-restart-destination-tests--gone (&rest buffers)
  "End BUFFERS as their session's end did."
  (dolist (buffer buffers)
    (with-current-buffer buffer (set-buffer-modified-p nil))
    (kill-buffer buffer)))

(defun warm-restart-destination-tests--visit (file text)
  "Visit the new FILE, holding TEXT."
  (write-region text nil file nil 'silent)
  (find-file-noselect file))

(defun warm-restart-destination-tests--in (buffer)
  (with-current-buffer buffer (buffer-string)))

(ert-deftest warm-restart-destination-a-text-spares-a-namesake-s-file ()
  ;; Its namesake visits a file, unedited, or is a view of one that does:
  ;; a save there would write the text over that file.
  (dolist (view '(nil t))
    (warm-restart-destination-tests--with
      (let ((notes (warm-restart-destination-tests--typed "wrd-notes" "carried notes")) (image nil))
        (setq image (warm-restart-write))
        (warm-restart-destination-tests--gone notes)
        (let* ((file (warm-restart-destination-tests--visit (expand-file-name (if view "wrd-base" "wrd-notes") dir) "the file"))
               (namesake (if view (make-indirect-buffer file "wrd-notes") file))
               (report (warm-restart-restore-image image)))
          (should (equal (warm-restart-destination-tests--in namesake) "the file"))
          (should-not (buffer-modified-p namesake))
          (with-current-buffer "wrd-notes (restored)"
            (should (equal (buffer-string) "carried notes"))
            (should (buffer-modified-p))
            (should-not buffer-file-name)
            (should (eq major-mode 'text-mode)))
          (should (cl-some (lambda (p) (string-search "visits a file" (plist-get p :reason))) (plist-get report :problems)))
          ;; The image goes: this session's checkpoint holds the text.
          (should-not (file-exists-p (plist-get report :file)))
          (should (member "wrd-notes (restored)"
                          (mapcar (lambda (r) (plist-get r :name))
                                  (plist-get (car (warm-restart--read romacs-checkpoint--file)) :buffers)))))))))

(ert-deftest warm-restart-destination-a-file-is-visited-whatever-has-its-name ()
  ;; Another buffer of the file's name, edited, is not the file's.
  (dolist (edited '(nil t))
    (warm-restart-destination-tests--with
      (let ((visit (warm-restart-destination-tests--visit (expand-file-name "wrd-file" dir) "on disk")) (image nil))
        (when edited (with-current-buffer visit (insert "typed ")))
        (setq image (warm-restart-write))
        (warm-restart-destination-tests--gone visit)
        (let ((namesake (warm-restart-destination-tests--typed "wrd-file" "somebody's")))
          (warm-restart-restore-image image)
          (should (equal (warm-restart-destination-tests--in namesake) "somebody's"))
          (with-current-buffer (get-file-buffer (expand-file-name "wrd-file" dir))
            (should (equal (buffer-string) (if edited "typed on disk" "on disk")))
            (should (eq (and (buffer-modified-p) t) edited))))))))

(ert-deftest warm-restart-destination-a-failed-handler-kills-no-one-s-buffer ()
  ;; Somebody made a buffer of the view's name while its handler waited.
  (warm-restart-destination-tests--with
    (let* ((other nil)
           (desktop-buffer-mode-handlers
            (list (cons 'wrd-mode (lambda (&rest _)
                                    (setq other (warm-restart-destination-tests--typed "wrd-view" "somebody's"))
                                    (error "No answer"))))))
      (cl-letf (((symbol-function 'wrd-mode) #'fundamental-mode))
        (should (warm-restart--restore-one
                 '(:id "v" :name "wrd-view" :strategy handler :mode wrd-mode :directory "/")
                 [] (make-hash-table :test #'equal))))
      (should (buffer-live-p other))
      (should (equal (warm-restart-destination-tests--in other) "somebody's")))))

(ert-deftest warm-restart-destination-a-failed-remote-visit-kills-no-one-s-buffer ()
  ;; The file's host was waited for, and somebody visited it meanwhile.
  (warm-restart-destination-tests--with
    (let ((file "/ssh:wrd.invalid:/d/f") (other nil))
      (cl-letf (((symbol-function 'find-buffer-visiting) #'ignore)
                ((symbol-function 'file-exists-p) #'always)
                ((symbol-function 'find-file-noselect)
                 (lambda (&rest _)
                   (setq other (warm-restart-destination-tests--typed "f" "somebody's"))))
                ((symbol-function 'warm-restart--apply-common) (lambda (_) (error "Late failure"))))
        (warm-restart--restore-one (list :id "f" :name "f" :strategy 'file :file file :mode 'text-mode :directory "/")
                                   [] (make-hash-table :test #'equal)))
      (should (buffer-live-p other))
      (should (string-search "somebody's" (warm-restart-destination-tests--in other))))))

(ert-deftest warm-restart-destination-a-failed-text-leaves-only-its-rescue ()
  (warm-restart-destination-tests--with
    (cl-letf (((symbol-function 'warm-restart--apply-common) (lambda (_) (error "Late failure"))))
      (warm-restart--restore-one '(:id "t" :name "wrd-text" :strategy text :mode text-mode :blob 0 :directory "/")
                                 ["carried"] (make-hash-table :test #'equal)))
    (should (equal (warm-restart-destination-tests--in "wrd-text") "carried"))
    (should-not (get-buffer "wrd-text<2>"))))

(provide 'warm-restart-destination-tests)
;;; warm-restart-destination-tests.el ends here
