;;; romacs-checkpoint-background-tests.el --- A checkpoint on its way to the disk -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The idle session does not wait for the disk.  Until its checkpoint is
;; there, nothing may count it as written.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-checkpoint)

(declare-function romacs-gui-quit-confirmed "romacs-startup" ())
(defvar romacs-gui-quit-requested)
(defvar rcb-draft nil "The test's buffer holding unsaved text.")

(defmacro rcb--with (&rest body)
  "Run BODY as an idle interactive session holding the unsaved `rcb-draft',
its checkpoint directory its own."
  (declare (indent 0))
  `(let* ((root (make-temp-file "romacs-ckpt-" t))
          (romacs-checkpoint-directory (expand-file-name "checkpoints/" root))
          (romacs-checkpoint--owner-pid nil) (romacs-checkpoint--token nil)
          (romacs-checkpoint--file nil) (romacs-checkpoint--last-signature nil)
          (romacs-checkpoint--last-ids nil) (romacs-checkpoint--writing nil) (romacs-checkpoint--failure nil)
          (romacs-checkpoint--exit-confirmed nil) (noninteractive nil)
          (rcb-draft (generate-new-buffer "rcb-draft")))
     (unwind-protect
         (progn (rcb--type "first") ,@body)
       (romacs-checkpoint--clear)
       (with-current-buffer rcb-draft (set-buffer-modified-p nil))
       (kill-buffer rcb-draft)
       (set-file-modes root #o700)
       (delete-directory root t))))

(defun rcb--type (text)
  "Replace the draft with TEXT."
  (with-current-buffer rcb-draft (erase-buffer) (insert text)))

(defun rcb--files ()
  "Every file in the checkpoint directory, temporary ones too."
  (and (file-directory-p romacs-checkpoint-directory)
       (directory-files romacs-checkpoint-directory nil directory-files-no-dot-files-regexp)))

(defun rcb--saved ()
  "The draft's text in the one image on the disk."
  (pcase-let* ((`(,file) (directory-files romacs-checkpoint-directory t "\\.image\\'"))
               (`(,form . ,blobs) (warm-restart--read file)))
    (aref blobs (plist-get (cl-find "rcb-draft" (plist-get form :buffers) :key (lambda (r) (plist-get r :name)) :test #'equal)
                           :blob))))

(defmacro rcb--on-a-slow-disk (&rest body)
  "Run BODY while a write that is only looked for is never found done."
  (declare (indent 0))
  `(let ((settle (symbol-function 'romacs--session-image-settle)))
     (cl-letf (((symbol-function 'romacs--session-image-settle)
                (lambda (ticket &optional seconds) (and seconds (funcall settle ticket seconds)))))
       ,@body)))

(defmacro rcb--on-a-dead-disk (&rest body)
  "Run BODY while the disk takes nothing, however long anyone waits."
  (declare (indent 0))
  `(cl-letf (((symbol-function 'romacs--session-image-settle) #'ignore)) ,@body))

(defmacro rcb--saying (said &rest body)
  "Run BODY with what it says pushed on the variable SAID."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'message)
              (lambda (format &rest args) (when format (push (apply #'format format args) ,said)))))
     ,@body))

(defmacro rcb--logged (&rest body)
  "What BODY writes to standard error."
  (declare (indent 0))
  `(let ((chars nil))
     (cl-letf (((symbol-function 'external-debugging-output) (lambda (char) (push char chars)))) ,@body)
     (concat (nreverse chars))))

(ert-deftest romacs-checkpoint-background-counts-only-what-is-on-the-disk ()
  (rcb--with
    (rcb--on-a-slow-disk
      (romacs-checkpoint--on-idle)
      (should romacs-checkpoint--writing)
      (should-not romacs-checkpoint--file)
      (should-not (romacs-checkpoint--covers-p (list rcb-draft)))
      ;; Whoever relies on it waits for it.
      (should (romacs-checkpoint--hold (list rcb-draft))))
    (should-not romacs-checkpoint--writing)
    (should (equal (rcb--saved) "first"))
    (should (equal (rcb--files) (list (file-name-nondirectory romacs-checkpoint--file))))))

(ert-deftest romacs-checkpoint-background-hold-replaces-a-pending-namesake ()
  (rcb--with
    (should (eq (plist-get (romacs-checkpoint-now t) :status) 'writing))
    (let ((id (with-current-buffer rcb-draft (warm-restart--buffer-id))))
      (with-current-buffer rcb-draft (set-buffer-modified-p nil))
      (kill-buffer rcb-draft)
      (setq rcb-draft (generate-new-buffer "rcb-draft"))
      (rcb--type "other")
      (with-current-buffer rcb-draft (warm-restart--take-id id)))
    (should (equal (nth 2 romacs-checkpoint--writing)
                   (romacs-checkpoint--keys (plist-get (romacs-checkpoint--scan) :entries))))
    (should (romacs-checkpoint--hold (list rcb-draft)))
    (should (equal (rcb--saved) "other"))))

(ert-deftest romacs-checkpoint-background-an-exit-waits-and-writes-the-newest-text ()
  (rcb--with
    (rcb--on-a-slow-disk
      (rcb--type (make-string 4000000 ?x))
      (romacs-checkpoint--on-idle)
      (rcb--type "last")
      (romacs-checkpoint--at-exit))
    (should (equal (rcb--saved) "last"))
    (should (= (length (rcb--files)) 1))))

(ert-deftest romacs-checkpoint-background-no-quit-cuts-the-exit-short ()
  (rcb--with
    (let ((write (symbol-function 'romacs--session-image-write)))
      (cl-letf (((symbol-function 'romacs--session-image-write)
                 (lambda (&rest args) (setq quit-flag t) (apply write args))))
        ;; The key counts again once the image is written.
        (condition-case nil (romacs-checkpoint--at-exit) (quit nil))
        (setq quit-flag nil)))
    (should (equal (rcb--saved) "first"))))

(ert-deftest romacs-checkpoint-background-a-cleared-one-never-lands ()
  (dolist (clear (list #'romacs-checkpoint--clear
                       (lambda () (let ((romacs-checkpoint--exit-confirmed t)) (romacs-checkpoint--at-exit)))))
    (rcb--with
      (rcb--type (make-string 4000000 ?x))
      (romacs-checkpoint--on-idle)
      (should romacs-checkpoint--writing)
      (funcall clear)
      (should-not romacs-checkpoint--writing)
      ;; Nothing now, as if the process ended here, and nothing later.
      (should-not (rcb--files))
      (sleep-for 0.2)
      (should-not (rcb--files)))))

(ert-deftest romacs-checkpoint-background-the-end-waits-for-a-removal-on-its-way ()
  (rcb--with
    (romacs-checkpoint-now)
    ;; The disk is at another image as the save has the checkpoint removed.
    (romacs--session-image-write (expand-file-name "other" root) (make-string 32000000 ?x) nil)
    (with-current-buffer rcb-draft (set-buffer-modified-p nil))
    (romacs-checkpoint--after-save)
    (let ((romacs-checkpoint--exit-confirmed t)) (romacs-checkpoint--at-exit))
    (should-not (rcb--files))
    (should-not romacs-checkpoint--writing)))

(defun rcb--idle ()
  "Be idle once, long enough for the disk to answer and a while after, the
timer that follows an image on its way running early."
  (romacs-checkpoint--on-idle)
  (dotimes (_ 10) (sleep-for 0.01) (when romacs-checkpoint--writing (romacs-checkpoint--follow))))

(ert-deftest romacs-checkpoint-background-a-disk-that-refuses-is-asked-once-an-idle-time ()
  (skip-unless (/= (user-uid) 0))
  (dolist (what '(written removed))
    (rcb--with
      (romacs-checkpoint-now)
      (if (eq what 'written) (rcb--type "second") (with-current-buffer rcb-draft (set-buffer-modified-p nil)))
      (let* ((said nil) (asked 0) (count (lambda (&rest _) (cl-incf asked))))
        (advice-add 'romacs--session-image-write :before count)
        (advice-add 'romacs--session-image-remove :before count)
        (unwind-protect
            (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 60 0 0))))
              (rcb--saying said
                (set-file-modes romacs-checkpoint-directory #o500)
                (dotimes (idle 3)
                  (rcb--idle)
                  (should (= asked (1+ idle)))
                  (while romacs-checkpoint--writing (sleep-for 0.01) (romacs-checkpoint--follow)))
                ;; The same failure, said once; again after one that did not fail.
                (should (= 1 (length said)))
                (set-file-modes romacs-checkpoint-directory #o700)
                (rcb--idle)
                (while (not (romacs-checkpoint--collect)) (sleep-for 0.01))
                (set-file-modes romacs-checkpoint-directory #o500)
                (rcb--type "third")
                (rcb--idle)
                (while (not (romacs-checkpoint--collect)) (sleep-for 0.01))
                (should (= 2 (length said)))))
          (set-file-modes romacs-checkpoint-directory #o700)
          (advice-remove 'romacs--session-image-write count)
          (advice-remove 'romacs--session-image-remove count))))))

(ert-deftest romacs-checkpoint-background-a-removal-that-fails-is-tried-again ()
  (skip-unless (/= (user-uid) 0))
  (dolist (again (list #'romacs-checkpoint-now
                       (lambda () (let ((romacs-checkpoint--exit-confirmed t)) (romacs-checkpoint--at-exit)))))
    (rcb--with
      (romacs-checkpoint-now)
      (with-current-buffer rcb-draft (set-buffer-modified-p nil))
      (set-file-modes romacs-checkpoint-directory #o500)
      (let ((inhibit-message t))
        (should (eq (plist-get (romacs-checkpoint-now) :status) 'failed)))
      (should (rcb--files))
      (set-file-modes romacs-checkpoint-directory #o700)
      (funcall again)
      (should-not (rcb--files)))))

(ert-deftest romacs-checkpoint-background-a-failure-is-said-once-and-tried-again ()
  (skip-unless (/= (user-uid) 0))
  (rcb--with
    (romacs-checkpoint-now)
    (let ((said nil))
      (rcb--saying said
        (rcb--type "second")
        (set-file-modes romacs-checkpoint-directory #o500)
        (romacs-checkpoint--on-idle)
        (while romacs-checkpoint--writing (romacs-checkpoint--follow) (sleep-for 0.01))
        (should (= (length said) 1))
        (should (string-match-p "\\`Checkpoint not written: .*checkpoint-" (car said)))
        ;; The last good one is still there, and still this session's.
        (should (equal (rcb--saved) "first"))
        (set-file-modes romacs-checkpoint-directory #o700)
        (romacs-checkpoint--on-idle)
        (while romacs-checkpoint--writing (romacs-checkpoint--follow) (sleep-for 0.01))
        (should (= (length said) 1))
        (should (equal (rcb--saved) "second"))
        (should (romacs-checkpoint--covers-p (list rcb-draft)))
        ;; One that failed holds nothing, though the last one has the buffer.
        (rcb--type "third")
        (set-file-modes romacs-checkpoint-directory #o500)
        (should-not (romacs-checkpoint--hold (list rcb-draft)))
        (set-file-modes romacs-checkpoint-directory #o700)
        (should (romacs-checkpoint--hold (list rcb-draft)))
        (should (equal (rcb--saved) "third"))))))

(ert-deftest romacs-checkpoint-background-text-typed-meanwhile-follows ()
  (rcb--with
    (rcb--on-a-slow-disk
      (romacs-checkpoint--on-idle)
      (let ((first romacs-checkpoint--writing))
        (rcb--type "second")
        ;; A second idle time queues nothing behind the first.
        (romacs-checkpoint--on-idle)
        (should (equal romacs-checkpoint--writing first))))
    (should (romacs-checkpoint--collect t))
    (should (equal (rcb--saved) "first"))
    ;; Nothing is captured while the user types; idle again, it is.
    (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 1 0 0)))) (romacs-checkpoint--follow))
    (should-not romacs-checkpoint--writing)
    (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 60 0 0)))) (romacs-checkpoint--follow))
    (should romacs-checkpoint--writing)
    (should (romacs-checkpoint--hold (list rcb-draft)))
    (should (equal (rcb--saved) "second"))))

;;;; The GUI's own quit

(ert-deftest romacs-checkpoint-background-a-dead-disk-stops-no-gui-quit ()
  (unless (fboundp 'romacs-gui-quit-confirmed) (load "romacs-startup" nil t))
  (rcb--with
    (let ((romacs-gui-quit-requested nil))
      (romacs-checkpoint-now)
      (cl-letf (((symbol-function 'romacs--session-image-settle)
                 (lambda (_ticket &optional seconds) (when (and seconds (> seconds 1)) (signal 'quit nil)))))
        (condition-case nil (romacs-gui-quit-confirmed) (quit nil)))
      (should romacs-gui-quit-requested))))

;;;; A disk that does not answer

(ert-deftest romacs-checkpoint-background-a-dead-disk-holds-nobody ()
  (rcb--with
    (let ((said nil))
      (rcb--on-a-dead-disk
        (rcb--saying said
          (romacs-checkpoint--on-idle)
          (let ((first romacs-checkpoint--writing))
            (should first)
            (should (plist-member (romacs-checkpoint-status) :file))
            ;; One asked for says so, and queues nothing behind it.
            (should (eq (plist-get (romacs-checkpoint-now) :status) 'writing))
            (should (eq romacs-checkpoint--writing first)))
          (should-not (romacs-checkpoint--hold (list rcb-draft)))))
      (should (cl-every (lambda (line) (string-match-p "C-g stops waiting" line)) said))
      (should said))
    ;; What it took in the end counts.
    (should (romacs-checkpoint--hold (list rcb-draft)))))

(ert-deftest romacs-checkpoint-background-an-exit-leaves-a-dead-disk-and-says-so ()
  ;; Waited out, or left with C-g, which counts though the exit inhibits it.
  (dolist (leave (list #'ignore (lambda () (signal 'quit nil))))
    (rcb--with
      (romacs-checkpoint-now)
      (rcb--type "second")
      (let* ((said nil) (inhibited :never)
             (logged (rcb--logged
                       (rcb--saying said
                         (cl-letf (((symbol-function 'romacs--session-image-settle)
                                    (lambda (_ticket &optional seconds) (when (and seconds (> seconds 1))
                                                                    (setq inhibited inhibit-quit)
                                                                    (funcall leave)))))
                           (romacs-checkpoint--at-exit))))))
        (should (null inhibited))
        (should (cl-some (lambda (line) (string-match-p "C-g stops waiting" line)) said))
        (should (string-match-p "without the newest unsaved text; the last checkpoint: .*checkpoint-" logged))))))

(ert-deftest romacs-checkpoint-background-a-failure-at-exit-is-said ()
  (skip-unless (/= (user-uid) 0))
  (rcb--with
    (make-directory romacs-checkpoint-directory t)
    (set-file-modes romacs-checkpoint-directory #o500)
    (should (string-match-p "the last checkpoint: none" (rcb--logged (romacs-checkpoint--at-exit))))
    (set-file-modes romacs-checkpoint-directory #o700)
    (should (equal (rcb--logged (romacs-checkpoint--at-exit)) ""))
    (should (equal (rcb--saved) "first"))))

(ert-deftest romacs-checkpoint-background-a-confirmed-exit-leaves-a-dead-disk ()
  (rcb--with
    (romacs-checkpoint-now)
    (rcb--type "second")
    (rcb--on-a-dead-disk
      (romacs-checkpoint--on-idle)
      (let ((romacs-checkpoint--exit-confirmed t) (file romacs-checkpoint--file))
        (should (string-search file (rcb--logged (romacs-checkpoint--at-exit))))))
    ;; Known to be gone only once the disk says so, however long that takes.
    (should romacs-checkpoint--file)
    (should (eq (romacs-checkpoint--collect t) t))
    (should-not romacs-checkpoint--file)
    ;; The one on its way neither outlived the removal nor is followed.
    (should-not (rcb--files))
    (sleep-for 0.3)
    (should-not (rcb--files))))

(ert-deftest romacs-checkpoint-background-a-key-ends-the-wait-not-the-exit ()
  (rcb--with
    (romacs-checkpoint-now)
    (let ((romacs-checkpoint--exit-confirmed t) (file romacs-checkpoint--file) (inhibit-message t))
      (cl-letf (((symbol-function 'romacs--session-image-settle)
                 (lambda (_ticket &optional seconds) (when (and seconds (> seconds 1)) (signal 'quit nil)))))
        (let ((logged (rcb--logged (should-not (condition-case nil (ignore (romacs-checkpoint--at-exit)) (quit 'quit))))))
          (should (string-search file logged)))))))

(ert-deftest romacs-checkpoint-background-the-mode-off-writes-nothing-more ()
  (rcb--with
    (let ((romacs-checkpoint-mode t) (romacs-checkpoint--timer nil) (kill-emacs-hook nil))
      (rcb--on-a-slow-disk
        (romacs-checkpoint--on-idle)
        (should romacs-checkpoint--writing)
        (rcb--type "second")
        (romacs-checkpoint-mode -1))
      ;; Idle long enough for whatever follows an image on its way.
      (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 60 0 0)))) (sleep-for 1.3))
      (should-not romacs-checkpoint--writing)
      (should-not (rcb--files)))))

(ert-deftest romacs-checkpoint-background-whoever-asks-first-says-the-failure ()
  (skip-unless (/= (user-uid) 0))
  (dolist (ask (list #'romacs-checkpoint-status #'romacs-checkpoint-now #'romacs-checkpoint--follow
                     (lambda () (romacs-checkpoint--hold (list rcb-draft)))))
    (rcb--with
      (make-directory romacs-checkpoint-directory t)
      (set-file-modes romacs-checkpoint-directory #o500)
      (let ((said nil))
        (rcb--saying said
          (romacs-checkpoint--on-idle)
          (sleep-for 0.3)
          (should-not said)
          (set-file-modes romacs-checkpoint-directory #o700)
          (funcall ask)
          (romacs-checkpoint-status))
        (should (= (cl-count-if (lambda (line) (string-match-p "\\`Checkpoint not written: .*ermission denied" line)) said) 1))))))

(ert-deftest romacs-checkpoint-background-one-that-may-not-last-is-kept-and-not-relied-on ()
  (rcb--with
    (let ((settle (symbol-function 'romacs--session-image-settle)) (said nil))
      (cl-letf (((symbol-function 'romacs--session-image-settle)
                 (lambda (&rest args) (when-let* ((landed (apply settle args))) (cons (car landed) "Input/output error")))))
        (rcb--saying said
          (should (eq (plist-get (romacs-checkpoint-now) :status) 'written))
          (should (equal (rcb--saved) "first"))
          (should (equal (length said) 1))
          (should (string-match-p "may not outlive a power cut: Input/output error" (car said)))
          ;; Nor is it written again at each idle time.
          (should (eq (plist-get (romacs-checkpoint-now t) :status) 'skipped))
          (should-not (romacs-checkpoint--hold (list rcb-draft)))))
      (should (romacs-checkpoint--hold (list rcb-draft))))))

(ert-deftest romacs-checkpoint-background-a-save-waits-for-no-disk ()
  (rcb--with
    (romacs-checkpoint-now)
    (let ((file romacs-checkpoint--file))
      (rcb--on-a-dead-disk
        (with-current-buffer rcb-draft (set-buffer-modified-p nil))
        (romacs-checkpoint--after-save)
        ;; What is typed then goes to the disk after the removal.
        (rcb--type "second")
        (should (eq (plist-get (romacs-checkpoint-now t) :status) 'writing)))
      (should (romacs-checkpoint--hold (list rcb-draft)))
      (should (equal romacs-checkpoint--file file))
      (should (equal (rcb--saved) "second")))))

(ert-deftest romacs-checkpoint-background-an-image-on-its-way-holds-nothing ()
  ;; The one on the disk has the text; one without it is to replace it.
  (rcb--with
    (with-temp-buffer
      (rename-buffer "rcb-other")
      (insert "other")
      (romacs-checkpoint-now)
      (should (romacs-checkpoint--covers-p (list rcb-draft)))
      (rcb--on-a-dead-disk
        (with-current-buffer rcb-draft (setq warm-restart-left-out "for a while"))
        (should (eq (plist-get (romacs-checkpoint-now t) :status) 'writing))
        (with-current-buffer rcb-draft (setq warm-restart-left-out nil))
        (should-not (romacs-checkpoint--covers-p (list rcb-draft)))))
    (should (romacs-checkpoint--hold (list rcb-draft)))
    (should (equal (rcb--saved) "first"))))

(provide 'romacs-checkpoint-background-tests)
;;; romacs-checkpoint-background-tests.el ends here
