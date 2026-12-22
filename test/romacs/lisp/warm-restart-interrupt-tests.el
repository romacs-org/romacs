;;; warm-restart-interrupt-tests.el --- A C-g during a restart's start -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Until its successor is started a restart can be taken back, and leaves
;; nothing behind that restores the old text or ends the session; from
;; there on a C-g cannot leave a session a supervisor is about to end.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)

(defvar romacs-server-name)

(defmacro warm-restart-interrupt-tests--with (server &rest body)
  "Run BODY as server SERVER with directories of its own, never ending."
  (declare (indent 1))
  `(let* ((dir (file-name-as-directory (make-temp-file "romacs-wr-interrupt-" t)))
          (warm-restart-directory (expand-file-name "images/" dir))
          (romacs-checkpoint-directory (expand-file-name "checkpoints/" dir))
          (romacs-checkpoint--owner-pid nil) (romacs-checkpoint--file nil)
          (process-environment (cons (concat "XDG_STATE_HOME=" dir) process-environment))
          (warm-restart-before-handover-functions nil) (kill-emacs-hook nil)
          (romacs-server-name ,server) (ended nil))
     (unwind-protect
         (cl-letf (((symbol-function 'romacs-restart--own-side-p) #'always)
                   ((symbol-function 'kill-emacs) (lambda (&rest _) (setq ended t quit-flag nil) (throw 'ended t))))
           ,@body)
       (setq quit-flag nil)
       (delete-directory dir t))))

(defun warm-restart-interrupt-tests--quit ()
  "A C-g, taken at the next look for one."
  (setq quit-flag t)
  (dotimes (i 100000) (ignore i)))

(defun warm-restart-interrupt-tests--files (dir)
  "The files under DIR but the image itself, which a failed restart names."
  (seq-remove (lambda (file) (string-match-p "/images/[^/]*\\.image\\'" file)) (directory-files-recursively dir "")))

(ert-deftest warm-restart-interrupt-a-quit-in-the-start-takes-the-restart-back ()
  ;; The supervisor may be running already: its plan goes with the rest.
  (dolist (server '("wri" nil))
    (warm-restart-interrupt-tests--with server
      (cl-letf (((symbol-function (if server 'romacs-restart--supervise 'romacs-restart--start))
                 (lambda (&rest _) (warm-restart-interrupt-tests--quit))))
        (should-error (catch 'ended (romacs-restart t)) :type 'user-error))
      (should-not ended)
      (should-not warm-restart--operation)
      (should-not (and server (warm-restart--pending-image server)))
      (should-not (warm-restart-interrupt-tests--files dir)))))

(ert-deftest warm-restart-interrupt-a-started-restart-goes-on ()
  ;; A C-g cuts a hook short, no other, and one after them ends nothing:
  ;; the supervisor waits for this session's end.
  (warm-restart-interrupt-tests--with "wri"
    (let ((ran nil) (edited (find-file-noselect (concat dir "edited"))))
      (setq kill-emacs-hook (list (lambda () (push 'first ran) (warm-restart-interrupt-tests--quit) (push 'past ran))
                                  (lambda () (push 'second ran))))
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-restart--supervise) #'ignore)
                    ((symbol-function 'unlock-buffer) #'warm-restart-interrupt-tests--quit))
            (with-current-buffer edited (let ((create-lockfiles nil)) (insert "typed")))
            (catch 'ended (romacs-restart t)))
        (with-current-buffer edited (set-buffer-modified-p nil))
        (kill-buffer edited))
      (should ended)
      (should (equal ran '(second first)))
      (should (warm-restart--pending-image "wri")))))

(ert-deftest warm-restart-interrupt-a-successor-without-its-image-is-not-started ()
  ;; The successor of a session that is no server waits for its end too.
  (let* ((dir (file-name-as-directory (make-temp-file "romacs-wr-interrupt-" t)))
         (image (concat dir "a.image")) (mark (concat dir "started")) (script (concat dir "successor")))
    (unwind-protect
        (progn
          (write-region (format "#!/bin/sh\ntouch %s\n" mark) nil script nil 'silent)
          (set-file-modes script #o700)
          (dolist (there '(nil t))
            (when there (write-region "image" nil image nil 'silent))
            (cl-letf (((symbol-function 'emacs-pid) (lambda () 99999999)))
              (romacs-restart--start (list script) image (concat dir "log")))
            (with-timeout (5) (while (and there (not (file-exists-p mark))) (sleep-for 0.02)))
            (unless there (sleep-for 0.3))
            (should (eq there (file-exists-p mark)))))
      (delete-directory dir t))))

(provide 'warm-restart-interrupt-tests)
;;; warm-restart-interrupt-tests.el ends here
