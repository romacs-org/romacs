;;; romacs-checkpoint-ends-tests.el --- A session may end at any step  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Two images hold a session's unsaved text, as when one ended before it
;; let go of the one it went on from, some of it the same in both and some
;; in two versions.  The next session ends at each step of its start.  Then
;; every text still wanted is in a whole image on the disk, and the session
;; after it has each of those once: never twice, and never not at all.
;; Sessions are taken in turn by one process: an end is a `throw' and its
;; buffers go.
;; crates/romacs-vm-gui/tests/warm_restart.rs kills real ones.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-checkpoint-test-support)

(defvar romacs-server-name)
(defvar rce-pid nil "The pid of the session whose turn it is.")
(defvar rce-end nil "The (STEP . HOW) the session ends at, HOW `killed' or `confirmed', or nil.")
(defvar rce-reached nil "The steps sessions ended at.")
(defvar rce-let-go nil "The texts here when the user confirmed the session's end: theirs to lose.")
(defvar rce-uncertain nil "Non-nil while nothing written is sure to outlive a power cut.")

(defconst rce-texts '("beta typed" "gamma read-only" "alpha draft" "delta draft") "What was typed and never saved.")
(defconst rce-older-texts '("beta typed" "gamma read-only" "alpha first" "delta first") "The same as the older image has it.")

(defun rce--at (step)
  "End the session when STEP is where it ends."
  (when (eq step (car rce-end))
    (pcase-let ((`(,_ . ,how) rce-end))
      (setq rce-end nil)
      (cl-pushnew step rce-reached)
      (when (eq how 'confirmed)
        (setq rce-let-go (seq-filter (lambda (text) (> (rce--copies text) 0)) (append rce-texts rce-older-texts)))
        (let ((romacs-checkpoint--exit-confirmed t)) (romacs-checkpoint--at-exit)))
      (throw 'rce-ended 'ended))))

(defmacro rce--stepping (steps &rest body)
  "Run BODY with an end possible at STEPS, each (STEP WHERE FUNCTION WHEN),
WHERE `before' or `after' FUNCTION's call, one where the form WHEN, if
given, was non-nil at the call."
  (declare (indent 1))
  `(cl-letf* ,(cl-loop for (step where function . when) in steps for old = (make-symbol "old")
                       append `((,old (symbol-function ',function))
                                ((symbol-function ',function)
                                 (lambda (&rest args)
                                   ,(if (eq where 'before) `(progn (rce--at ',step) (apply ,old args))
                                      `(let ((counts ,(if when (car when) t)))
                                         (prog1 (apply ,old args) (when counts (rce--at ',step)))))))))
     ,@body))

(defun rce--forget-buffers ()
  "Lose every buffer of the session, as its end does."
  (dolist (buffer (seq-difference (buffer-list) rct-before))
    (when (buffer-live-p buffer) (rct--forget buffer))))

(defmacro rce--session (pid &rest body)
  "Run BODY as the session PID; its timers go with it."
  (declare (indent 1))
  `(let ((rce-pid ,pid) (romacs-checkpoint--owner-pid nil) (romacs-checkpoint--token nil)
         (romacs-checkpoint--written nil) (romacs-checkpoint--writing nil)
         (romacs-checkpoint--captured (make-hash-table :test #'eq))
         (romacs-checkpoint-mode t) (romacs-checkpoint--start-with nil)
         (warm-restart--operation nil) (warm-restart-last-report nil) (timers (copy-sequence timer-list)))
     (unwind-protect (progn ,@body)
       (mapc #'cancel-timer (seq-difference timer-list timers #'eq)))))

(defun rce--start (&optional clean)
  "Start as `romacs-server-start' and `romacs-checkpoint-mode' do, CLEAN as
--clean does, and go on until all is quiet."
  (when clean (setq romacs-checkpoint--start-with 'clean))
  (if-let* ((image (and (not clean) (warm-restart--pending-image romacs-server-name))))
      (progn (setq romacs-checkpoint--start-with 'restore) (warm-restart-restore-image image t))
    (romacs-checkpoint--startup-check))
  (let ((deadline (+ (float-time) 5)))
    (while (and warm-restart--operation (< (float-time) deadline)) (sleep-for 0.002)))
  ;; What gone sessions left comes after the restore.
  (sleep-for 0.002))

(defun rce--type (alpha delta)
  "Put ALPHA in the buffer alpha, and DELTA in the field of the view delta."
  (with-current-buffer "alpha" (erase-buffer) (insert alpha))
  (with-current-buffer "delta" (setq rct-typed delta)))

(defun rce--write-two (kind newest)
  "The images a session of KIND left, one cut short when NEWEST is `corrupt',
and an older whole one, of the text it had then; its buffers are gone."
  (rce--session 99999001
    (rct--text "alpha" "")
    (rct--view "delta" nil)
    (with-current-buffer (find-file-noselect (rct--file "beta.txt" "disk\n")) (insert "beta typed"))
    (with-current-buffer (rct--text "gamma" "gamma read-only") (setq buffer-read-only t))
    (rce--type "alpha first" "delta first")
    (let ((older (expand-file-name "claiming-99999000-1-checkpoint-99999001-1.image" romacs-checkpoint-directory)) image)
      (rename-file (plist-get (romacs-checkpoint-now) :file) older)
      (set-file-times older (time-subtract nil 60))
      (setq romacs-checkpoint--written nil)
      (rce--type "alpha draft" "delta draft")
      (setq image (if (eq kind 'restart) (warm-restart-write) (plist-get (romacs-checkpoint-now) :file)))
      (when (eq kind 'restart) (warm-restart--publish-pending image romacs-server-name))
      (when (eq newest 'corrupt)
        (let ((bytes (rct--bytes image)) (coding-system-for-write 'no-conversion))
          (write-region (substring bytes 0 -1) nil image nil 'silent)))))
  (rce--forget-buffers))

(defun rce--copies (text)
  "How many of the test's buffers hold TEXT, a view in its field."
  (cl-count-if (lambda (buffer)
                 (and (not (string-prefix-p " " (buffer-name buffer)))
                      (with-current-buffer buffer
                        (or (string-search text (buffer-string)) (and rct-typed (string-search text rct-typed))))))
               (seq-difference (buffer-list) rct-before)))

(defun rce--on-disk ()
  "What the whole images on the disk hold unsaved, as one string."
  (mapconcat (lambda (file)
               (condition-case nil
                   (pcase-let ((`(,form . ,blobs) (warm-restart--read (expand-file-name file romacs-checkpoint-directory))))
                     (concat (mapconcat #'identity blobs "\n")
                             (mapconcat (lambda (record) (or (plist-get record :unsaved) "")) (plist-get form :buffers) "\n")))
                 (error "")))
             (rct--directory-files) "\n"))

(defun rce--run (kind newest step)
  "What is wrong after a session of KIND ends at STEP, with NEWEST what is
the matter with the newest image; nil when nothing is."
  (rct--with
    (let ((warm-restart-directory rct-root) (romacs-server-name "daily") (inhibit-message t) (warning-minimum-log-level :emergency)
          (desktop-buffer-mode-handlers
           (cons (cons 'rct-view-mode (lambda (_file name data) (rct--view name (plist-get data :field)))) desktop-buffer-mode-handlers))
          (settle (symbol-function 'romacs--session-image-settle)) (rce-let-go nil))
      (cl-letf (((symbol-function 'emacs-pid) (lambda () rce-pid))
                ((symbol-function 'external-debugging-output) #'ignore)
                ((symbol-function 'romacs-checkpoint--proc-info)
                 (lambda (pid) (and (eql pid rce-pid) (list :alive t :proc-start (number-to-string pid)))))
                ((symbol-function 'romacs--session-image-settle)
                 (lambda (&rest args)
                   (let ((landed (apply settle args))) (if (and landed rce-uncertain) (cons (car landed) "I/O error") landed)))))
        (rce--write-two kind newest)
        (rce--session 99999002
          (let ((rce-uncertain (eq newest 'uncertain)) (rce-end (cons step (if (eq kind 'quit) 'confirmed 'killed))))
            (catch 'rce-ended
             (rce--stepping ((claimed after romacs-checkpoint--claim) (restoring after warm-restart--restore-one)
                            (captured before romacs--session-image-write) (writing after romacs--session-image-write)
                            (landed after romacs-checkpoint--collect romacs-checkpoint--writing) (removing before romacs-checkpoint--remove)
                            (removed after romacs-checkpoint--remove))
              (rce--start (eq kind 'clean))))
            ;; Ended before the disk took its image, or that did not last.
            (when (or rce-uncertain (memq step '(captured writing)))
              (funcall settle (romacs--session-image-remove (romacs-checkpoint--own-file)) 5))))
        (rce--forget-buffers)
        (let ((left (rce--on-disk)) (wrong nil))
          (dolist (text (seq-difference (if (eq newest 'corrupt) rce-older-texts (seq-union rce-texts rce-older-texts)) rce-let-go))
            (unless (string-search text left) (push (list kind newest step text 'lost) wrong)))
          (rce--session 99999003
            (rce--start)
            (dolist (text (seq-union rce-texts rce-older-texts))
              (let ((copies (rce--copies text)) (wanted (if (string-search text left) 1 0)))
                (unless (= copies wanted) (push (list kind newest step text copies 'not wanted) wrong)))))
          wrong)))))

(ert-deftest romacs-checkpoint-ends-no-step-loses-a-text ()
  :expected-result :failed
  (let ((steps '(claimed restoring captured writing landed removing removed)) (failed nil))
    (dolist (kind '(restart crash clean quit))
      (dolist (newest '(good corrupt uncertain))
        (let ((rce-reached nil))
          (dolist (step (cons 'never steps)) (setq failed (append (rce--run kind newest step) failed)))
          ;; An image nobody may rely on lets go of none.
          (should (seq-set-equal-p rce-reached (if (eq newest 'uncertain) (seq-difference steps '(removing removed)) steps))))))
    (should-not failed)))

(provide 'romacs-checkpoint-ends-tests)
;;; romacs-checkpoint-ends-tests.el ends here
