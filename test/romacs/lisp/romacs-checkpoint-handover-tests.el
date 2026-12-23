;;; romacs-checkpoint-handover-tests.el --- Text typed while a session restarts  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A restart's image is made before its successor is started and before the
;; hooks of the old session's end, and both let other turns run
;; (crates/romacs-vm/tests/parked_turns/restart_end.rs has a real one type).
;; What they type is in the checkpoint that end leaves, and the successor
;; brings it back.  Both sessions are this process, the old one under a pid
;; no process has.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-checkpoint-test-support)

(defvar romacs-server-name)

(defun rch--restart (server typing &optional hook)
  "Restart this session, SERVER's or no server's, as the dead process:
TYPING runs while its successor starts, HOOK on `kill-emacs-hook'.  Return
its image, its buffers gone and its checkpoint a dead process's."
  (let ((romacs-server-name server) (kill-emacs-hook (and hook (list hook))) (name (warm-restart--image-name))
        (warm-restart-before-handover-functions nil) image)
    (romacs-checkpoint--hooks t)
    (cl-letf (((symbol-function 'warm-restart--check-first) #'ignore)
              ((symbol-function 'warm-restart--image-name)
               (lambda () (replace-regexp-in-string "-[0-9]+\\.image\\'" (format "-%d.image" rct--dead-pid) name)))
              ((symbol-function 'romacs-checkpoint--meta)
               (lambda () (list :version 1 :pid rct--dead-pid :host (system-name) :boot-id (romacs-checkpoint--boot-id)
                                :server romacs-server-name)))
              ((symbol-function 'romacs-restart--spawn) (lambda (file) (setq image file) (funcall typing)))
              ((symbol-function 'kill-emacs) #'ignore))
      (warm-restart--handover t))
    (when romacs-checkpoint--file
      (rename-file romacs-checkpoint--file
                   (expand-file-name (format "checkpoint-%d-1.image" rct--dead-pid) romacs-checkpoint-directory)))
    (rct--disown)
    (dolist (buffer (seq-difference (buffer-list) rct-before)) ; a clone goes with its base
      (when (buffer-live-p buffer) (rct--forget buffer)))
    image))

(defun rch--left ()
  "The checkpoints the dead process left."
  (seq-filter (lambda (name) (string-prefix-p (format "checkpoint-%d-" rct--dead-pid) name)) (rct--directory-files)))

(defun rch--take-up ()
  "Run the timers that look for what the old session left, once; how many."
  (let ((timers (seq-filter (lambda (timer) (eq (timer--function timer) #'romacs-checkpoint--after-restart)) timer-list)))
    (dolist (timer timers (length timers))
      (cancel-timer timer)
      (apply (timer--function timer) (timer--args timer)))))

(defun rch--texts ()
  "The unsaved texts of the test's buffers, sorted."
  (sort (cl-loop for buffer in (buffer-list)
                 when (and (not (memq buffer rct-before)) (buffer-modified-p buffer)
                           (not (string-prefix-p " " (buffer-name buffer))))
                 collect (with-current-buffer buffer (buffer-string)))
        #'string<))

(defmacro rch--with (&rest body)
  "Run BODY with `notes' and `other' two typed texts, both in the image a
restart makes, and `add' adding a text to `notes'."
  (declare (indent 0))
  `(rct--with
     (let* ((warm-restart-directory rct-root) (warning-minimum-log-level :emergency) (inhibit-message t)
            (notes (rct--text "rch-notes" "first")) (other (rct--text "rch-other" "other"))
            (add (lambda (text) (with-current-buffer notes (goto-char (point-max)) (insert text)))))
       (ignore other add)
       ,@body)))

(ert-deftest romacs-checkpoint-handover-what-was-typed-past-the-image-comes-back ()
  ;; While the successor starts, and in a hook past the checkpoint's own.
  (dolist (server '("rch" nil))
    (dolist (late '(start hook new))
      (rch--with
        (let* ((image (rch--restart server
                                    (pcase late
                                      ('start (lambda () (funcall add " late")))
                                      ('new (lambda () (rct--text "rch-new" "first late")))
                                      (_ #'ignore))
                                    (and (eq late 'hook) (lambda () (funcall add " late"))))))
          (should-not (string-search "late" (rct--bytes image)))
          (should (= (length (rch--left)) 1))
          (let ((romacs-server-name server)) (warm-restart-restore-image image) (should (= (rch--take-up) 1)))
          (should (equal (rch--texts) '("first" "first late" "other")))
          ;; It went once this session's own checkpoint had it.
          (should-not (rch--left))
          (should-not (rct--claims))
          (should (string-search "first late" (rct--bytes romacs-checkpoint--file))))))))

(ert-deftest romacs-checkpoint-handover-what-was-typed-in-a-file-comes-back-beside-it ()
  (rch--with
    (let* ((file (rct--file "f.txt" "disk\n")) (buffer (find-file-noselect file)) image)
      (with-current-buffer buffer (insert "first "))
      (setq image (rch--restart "rch" (lambda () (with-current-buffer buffer (insert "late ")))))
      (warm-restart-restore-image image)
      (rch--take-up)
      (should (equal (rch--texts) '("first" "first disk\n" "first late disk\n" "other")))
      (should (equal (with-current-buffer "f.txt" (list buffer-file-name (buffer-string))) (list file "first disk\n")))
      (should (equal (rct--bytes file) "disk\n"))
      (should-not (rch--left)))))

(ert-deftest romacs-checkpoint-handover-what-was-typed-in-a-view-comes-back ()
  ;; A chat's draft: no text of its buffer, which its package fills.
  (dolist (typed '("draft one" "draft two"))
    (rch--with
      (let* ((desktop-buffer-mode-handlers
              (cons (cons 'rct-view-mode (lambda (_file name misc) (rct--view name (plist-get misc :field)))) desktop-buffer-mode-handlers))
             (view (rct--view "rch-view" "draft one"))
             (image (rch--restart "rch" (lambda ()
                                          (with-current-buffer view
                                            (setq rct-typed typed)
                                            (let ((inhibit-read-only t)) (insert "filled")))))))
        (should (eq (equal typed "draft one") (null (rch--left))))
        (warm-restart-restore-image image)
        (rch--take-up)
        (should (equal (buffer-local-value 'rct-typed (get-buffer "rch-view")) "draft one"))
        (should (equal (rch--texts) (append (and (equal typed "draft two") '("draft two")) '("first" "other"))))
        (should-not (rch--left))))))

(ert-deftest romacs-checkpoint-handover-a-clones-text-is-held-once ()
  ;; By its base's record, or by its own when its base is a view.
  (dolist (view '(nil t))
    (rch--with
      (let ((base (rct--text "rch-base" "typed")))
        (with-current-buffer base
          (when view (rct-view-mode) (setq-local desktop-save-buffer (lambda (_) '(view)))))
        (with-current-buffer (make-indirect-buffer base "rch-clone") (text-mode) (setq buffer-read-only nil))
        (let ((image (rch--restart "rch" #'ignore)))
          (should (string-search "typed" (rct--bytes image)))
          (should-not (rch--left)))))))

(ert-deftest romacs-checkpoint-handover-an-image-with-every-text-leaves-no-checkpoint ()
  (rch--with
    (romacs-checkpoint-now)
    (let ((image (rch--restart "rch" (lambda () (with-current-buffer notes (put-text-property 1 2 'face 'bold))))))
      (should-not (rct--directory-files))
      (warm-restart-restore-image image)
      (rch--take-up)
      (should (equal (rch--texts) '("first" "other"))))))

(ert-deftest romacs-checkpoint-handover-a-text-the-image-could-not-take-is-not-in-it ()
  ;; Its buffer has not changed since, but no record has it.
  (rch--with
    (let ((id (with-current-buffer notes (warm-restart--buffer-id))) (tick (with-current-buffer notes (warm-restart--tick)))
          (seen (list (list (list :buffer notes) nil (list (with-current-buffer notes (warm-restart--tick)))))))
      (should (equal (warm-restart--held-in (list :buffers (list (list :id id :blob 0))) seen) (list (list id tick))))
      (should-not (warm-restart--held-in (list :buffers (list (list :id "another" :blob 0) (list :id id))) seen))
      (romacs-checkpoint--at-handover nil)
      (should (member "rch-notes" (rct--names romacs-checkpoint--file))))))

(ert-deftest romacs-checkpoint-handover-the-last-look-is-made-again-when-it-changed-something ()
  ;; It asks packages, and this one types in a buffer looked at before.
  (rch--with
    (let* ((left 1)
           (warm-restart-blocker-functions
            (list (lambda () (when (and (eq (current-buffer) other) (> left 0)) (cl-decf left) (funcall add " late")) nil))))
      (with-current-buffer notes (warm-restart--buffer-id))
      (romacs-checkpoint--at-handover nil)
      (should (string-search "first late" (rct--bytes romacs-checkpoint--file)))
      ;; One that never ends is given up on, its last text but one kept.
      (setq left 1000)
      (cl-letf (((symbol-function 'romacs-checkpoint--log) #'ignore)) (romacs-checkpoint--at-handover nil))
      (should (< 980 left 1000))
      (should (string-search "first late late late" (rct--bytes romacs-checkpoint--file))))))

(ert-deftest romacs-checkpoint-handover-an-old-session-still-ending-is-waited-for ()
  (rch--with
    (let ((image (rch--restart "rch" (lambda () (funcall add " late")))) (alive t) (info (symbol-function 'romacs-checkpoint--proc-info)))
      (cl-letf (((symbol-function 'romacs-checkpoint--proc-info)
                 (lambda (pid) (if (eql pid rct--dead-pid) (list :alive alive) (funcall info pid)))))
        (warm-restart-restore-image image)
        (dotimes (_ 3) (should (= (rch--take-up) 1)))
        (should (equal (rch--texts) '("first" "other")))
        (setq alive nil)
        (should (= (rch--take-up) 1))
        (should (= (rch--take-up) 0))
        (should (equal (rch--texts) '("first" "first late" "other")))))))

(ert-deftest romacs-checkpoint-handover-what-is-not-recovered-is-named ()
  ;; The user recovers checkpoints themselves.
  (rch--with
    (let ((image (rch--restart "rch" (lambda () (funcall add " late")))) (romacs-checkpoint-auto-recover nil) said)
      (warm-restart-restore-image image)
      (cl-letf (((symbol-function 'display-warning) (lambda (_type text &rest _) (push text said)))) (rch--take-up))
      (should (string-search "1 crash checkpoint hold unsaved text" (car said)))
      (should (= (length (rch--left)) 1)))))

(ert-deftest romacs-checkpoint-handover-a-damaged-image-hides-no-checkpoint ()
  (rch--with
    (let ((image (rch--restart "rch" (lambda () (funcall add " late")))))
      (write-region "damaged" nil image nil 'silent)
      (should (plist-get (warm-restart-restore-image image) :error))
      (rch--take-up)
      ;; That checkpoint has every unsaved text.
      (should (equal (rch--texts) '("first late" "other"))))))

(ert-deftest romacs-checkpoint-handover-only-this-sessions-forebears-are-taken-up ()
  ;; A successor that did not come up took up the late text; another
  ;; server's crash is for a start to tell of.
  (rch--with
    (let ((image (rch--restart "rch" #'ignore)))
      (dolist (server '("rch" "elsewhere"))
        (let ((buffer (rct--text "rch-theirs" (concat "of " server))) (romacs-server-name server)
              (rct--dead-pid (+ rct--dead-pid (length server))))
          (rct--crash)
          (rct--forget buffer)))
      (let ((romacs-server-name "rch")) (warm-restart-restore-image image) (rch--take-up))
      (should (equal (rch--texts) '("first" "of rch" "other")))
      (should (= (length (romacs-checkpoint-stale)) 1)))))

(ert-deftest romacs-checkpoint-handover-a-checkpoint-hashes-only-what-changed ()
  (rch--with
    (let ((hashed 0) (hash (symbol-function 'buffer-hash)))
      (cl-letf (((symbol-function 'buffer-hash) (lambda (&rest args) (cl-incf hashed) (apply hash args))))
        (romacs-checkpoint-now)
        (should (= hashed 2))
        (funcall add " more")
        (romacs-checkpoint-now)
        (should (= hashed 3)))
      (dolist (record (rct--records romacs-checkpoint--file))
        (should (equal (plist-get record :hash) (buffer-hash (plist-get record :name))))))))

(provide 'romacs-checkpoint-handover-tests)
;;; romacs-checkpoint-handover-tests.el ends here
