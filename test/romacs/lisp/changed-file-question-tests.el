;;; changed-file-question-tests.el --- Editing a file that changed on disk  -*- lexical-binding: t -*-

;; The first edit of an unmodified buffer whose file changed asks what to
;; do.  Whatever is answered, neither the new text on disk nor the place
;; the user meant to edit may be lost.

(require 'ert)
(require 'cl-lib)
(require 'autorevert)

(defconst changed-file-question--new "AGENT WORK\nalpha beta gamma\n"
  "What another program writes in place of \"alpha beta gamma\".")

(defun changed-file-question--edit (command answer)
  "Call COMMAND at \"beta\" in a visited file that changed on disk.
The file is outside the home directory.
ANSWER is called for the key that answers the question.
Return the buffer's text and whether it is modified."
  (let* ((process-environment (cons "HOME=/nonexistent" process-environment))
         (abbreviated-home-dir nil)
         (file (make-temp-file "changed-file" nil ".txt" "alpha beta gamma\n"))
         (buffer (find-file-noselect file))
         (asked nil))
    (unwind-protect
        (with-current-buffer buffer
          (goto-char 7)
          (with-temp-buffer
            (insert changed-file-question--new)
            (write-region nil nil file nil 'silent))
          (let ((noninteractive nil))
            (cl-letf (((symbol-function 'discard-input) #'ignore)
                      ((symbol-function 'read-multiple-choice)
                       (lambda (&rest _) (setq asked t) (list (funcall answer)))))
              (condition-case nil (funcall command) (file-supersession nil))))
          (should asked)
          (list (buffer-string) (buffer-modified-p)))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-file file))))

(ert-deftest changed-file-question-a-revert-survives-a-change-group ()
  "Answering `r' to a command that is a change group keeps the file's new text.
Undo that was off stays off."
  (dolist (undo '(nil t))
    (should (equal (changed-file-question--edit
                    (lambda ()
                      (setq buffer-undo-list undo)
                      (unwind-protect (transpose-words 1)
                        (should (eq (eq buffer-undo-list t) undo))))
                    (lambda () ?r))
                   (list changed-file-question--new nil)))))

(ert-deftest changed-file-question-holds-back-auto-revert ()
  "Text the question is about does not change under it: `y' edits that text."
  (should (equal (changed-file-question--edit
                  (lambda () (kill-word 1))
                  (lambda ()
                    (auto-revert-mode 1)
                    (setq auto-revert-notify-modified-p t)
                    (auto-revert-buffer (current-buffer))
                    ?y))
                 '("alpha  gamma\n" t))))

(ert-deftest changed-file-question-holds-back-the-base-buffer ()
  "Asked in an indirect buffer, the text both show does not change either."
  (should (equal (changed-file-question--edit
                  (lambda ()
                    (let ((clone (make-indirect-buffer (current-buffer) " *clone*")))
                      (unwind-protect
                          (with-current-buffer clone (goto-char 7) (kill-word 1))
                        (kill-buffer clone))))
                  (lambda ()
                    (with-current-buffer (buffer-base-buffer)
                      (auto-revert-mode 1)
                      (setq auto-revert-notify-modified-p t)
                      (auto-revert-buffer (current-buffer)))
                    ?y))
                 '("alpha  gamma\n" t))))

(defun changed-file-question--during-output (locked key)
  "Answer a first-edit question with KEY after output changed the buffer."
  (let* ((file (make-temp-file "question" nil ".txt" "old"))
         (source (find-file-noselect file))
         (create-lockfiles locked) (lock (make-lock-file-name file))
         (read-char-choice-use-read-key nil) (use-short-answers t)
         (output (lambda ()
                   (with-current-buffer source
                     (let ((buffer-undo-list t) (inhibit-modification-hooks t))
                       (save-excursion (goto-char 1) (insert "output "))))))
         failure)
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer source)
          (if locked (make-symbolic-link "other@host.invalid.123" lock)
            (with-temp-file file (insert "new file")))
          (let ((noninteractive nil))
            (minibuffer-with-setup-hook
                (lambda () (timer-event-handler (run-at-time 0 nil output)))
              (condition-case err
                  (execute-kbd-macro (if (eq key ?r) "xry" (vector ?x key)))
                ((file-error quit) (setq failure err)))))
          (should (equal (buffer-string) (if (eq key ?r) "new file" "output old")))
          (when locked
            (should (equal (cadr failure) file))
            (should (equal (caddr failure) "other@host.invalid (pid 123)")))
          (when failure
            (if locked (cons (car failure) (cdddr failure))
              (list (car failure) (cadr failure)))))
      (when (buffer-live-p source)
        (with-current-buffer source (set-buffer-modified-p nil))
        (kill-buffer source))
      (when (file-symlink-p lock) (delete-file lock))
      (delete-file file))))

(ert-deftest changed-file-question-locked-during-output ()
  (dolist (key '(?q ?\C-g ?s ?p))
    (should (equal (changed-file-question--during-output t key)
                   (if (memq key '(?s ?p)) '(file-locked "Buffer changed while asking about the edit")
                     '(file-locked))))))

(ert-deftest changed-file-question-changed-during-output ()
  (dolist (key '(?r ?n ?y ?\C-g))
    (should (equal (changed-file-question--during-output nil key)
                   (pcase key
                     (?r '(file-supersession "File reverted"))
                     (?n '(file-supersession "File changed on disk"))
                     (?y '(file-supersession "Buffer changed while asking about the edit"))
                     ;; The command loop handles quit.
                     (_ nil))))))

(defun changed-file-question--save (failure)
  "Save an edited buffer over its changed file, answering yes.
With FAILURE, a condition the first write signals, save again.
Return the questions asked, last first, and the text on disk."
  (let* ((process-environment (cons "HOME=/nonexistent" process-environment))
         (abbreviated-home-dir nil) (create-lockfiles nil) (make-backup-files nil)
         (file (make-temp-file "changed-file" nil ".txt" "alpha\n"))
         (buffer (find-file-noselect file))
         (asked nil))
    (unwind-protect
        (with-current-buffer buffer
          (insert "mine ")
          (with-temp-file file (insert changed-file-question--new))
          (let ((noninteractive nil))
            (cl-letf (((symbol-function 'discard-input) #'ignore)
                      ((symbol-function 'yes-or-no-p) (lambda (_) (push 'save asked) t))
                      ((symbol-function 'read-multiple-choice) (lambda (&rest _) (push 'edit asked) '(?y))))
              (when failure
                (cl-letf (((symbol-function 'write-region) (lambda (&rest _) (signal failure nil))))
                  (condition-case nil (save-buffer) ((error quit) nil))))
              (save-buffer)))
          (list asked (with-temp-buffer (insert-file-contents file) (buffer-string))))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-file file))))

(ert-deftest changed-file-question-save-anyway-asks-once ()
  "A save the user agreed to asks no more; one that failed warns again."
  (should (equal (changed-file-question--save nil) '((save) "mine alpha\n")))
  (dolist (failure '(error quit))
    (should (equal (changed-file-question--save failure)
                   '((save save) "mine alpha\n")))))

(defun changed-file-question--auto-reverted (act)
  "Call ACT with the file in an auto-reverted buffer whose file just changed.
Return what it signalled, whether it was asked about, the text, whether it
is modified and point."
  (let* ((process-environment (cons "HOME=/nonexistent" process-environment))
         (abbreviated-home-dir nil) (create-lockfiles nil) (auto-revert-verbose nil)
         (file (make-temp-file "changed-file" nil ".txt" "alpha beta gamma\n"))
         (buffer (find-file-noselect file))
         (asked nil))
    (unwind-protect
        (with-current-buffer buffer
          (auto-revert-mode 1)
          (goto-char 7)
          (with-temp-file file (insert changed-file-question--new))
          (let* ((noninteractive nil)
                 (failure (cl-letf (((symbol-function 'discard-input) #'ignore)
                                    ((symbol-function 'read-multiple-choice)
                                     (lambda (&rest _) (setq asked t) '(?n))))
                            (condition-case err (progn (funcall act file) nil)
                              (file-supersession (cadr err))))))
            (list failure asked (buffer-string) (buffer-modified-p) (point))))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-file file))))

(ert-deftest changed-file-question-is-not-asked-when-a-revert-is-due ()
  "An unmodified buffer that auto-revert would refresh is, and the key dropped.
Point goes where auto-revert puts it."
  (let* ((reverted (changed-file-question--auto-reverted
                    (lambda (_) (setq auto-revert-notify-modified-p t) (auto-revert-buffer (current-buffer)))))
         (new (cdr reverted)))
    (should (equal reverted (list nil nil changed-file-question--new nil (nth 4 reverted))))
    (should (equal (changed-file-question--auto-reverted (lambda (_) (insert "x")))
                   (cons "File reverted" new)))
    (should (equal (changed-file-question--auto-reverted
                    (lambda (_)
                      (let ((clone (make-indirect-buffer (current-buffer) " *clone*")))
                        (unwind-protect (with-current-buffer clone (insert "x")) (kill-buffer clone)))))
                   (cons "File reverted" new)))))

(ert-deftest changed-file-question-is-asked-when-the-revert-fails ()
  "Text that auto-revert could not refresh, or may not, is asked about."
  (dolist (hinder (list (lambda () (setq-local revert-buffer-function (lambda (&rest _) (error "No"))))
                        (lambda () (auto-revert-mode -1))
                        (lambda () (setq-local inhibit-auto-revert-buffers (list (current-buffer))))))
    (should (equal (changed-file-question--auto-reverted (lambda (_) (funcall hinder) (insert "x")))
                   '("File changed on disk" t "alpha beta gamma\n" nil 7)))))

(ert-deftest changed-file-question-lets-another-buffer-write ()
  "Lisp that writes a file is not asked about the buffer that shows it."
  (let (written)
    (should (equal (seq-take (changed-file-question--auto-reverted
                              (lambda (file)
                                (with-temp-file file (insert "written\n"))
                                (setq written (with-temp-buffer (insert-file-contents file) (buffer-string)))))
                             2)
                   '(nil nil)))
    (should (equal written "written\n"))))

(defun changed-file-question--put (file text)
  "Make TEXT the contents of FILE as another program does, always at one time.
The time is 1970's first, as in a reproducible archive."
  (let ((temp (concat file ".new")))
    (write-region text nil temp nil 'silent)
    (set-file-times temp 0)
    (rename-file temp file t)))

(defvar changed-file-question--asked nil "The questions asked, last first.")

(defun changed-file-question--visiting (act)
  "Call ACT with a visited file, in its buffer, answering yes to all questions.
Return what ACT does."
  (let* ((process-environment (cons "HOME=/nonexistent" process-environment))
         (abbreviated-home-dir nil) (create-lockfiles nil) (auto-revert-verbose nil)
         (dir (file-name-as-directory (make-temp-file "changed-file" t)))
         (file (concat dir "f.txt")) (buffers (buffer-list)) (noninteractive nil))
    (setq changed-file-question--asked nil)
    (changed-file-question--put file "alpha beta gamma\n")
    (unwind-protect
        (cl-letf (((symbol-function 'discard-input) #'ignore)
                  ((symbol-function 'yes-or-no-p) (lambda (_) (push 'save changed-file-question--asked) t))
                  ((symbol-function 'read-multiple-choice) (lambda (&rest _) (push 'edit changed-file-question--asked) '(?y))))
          (with-current-buffer (find-file-noselect file)
            (buffer-enable-undo)
            (goto-char 7)
            (funcall act file)))
      (dolist (buffer (buffer-list))
        (unless (memq buffer buffers)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      (delete-directory dir t))))

(ert-deftest changed-file-question-reverts-the-buffer-being-edited ()
  "With the file visited by a symlink too, the edited buffer is the one reverted."
  (changed-file-question--visiting
   (lambda (file)
     (let ((link (concat file ".link")) (find-file-existing-other-name nil))
       (auto-revert-mode 1)
       (make-symbolic-link file link)
       (with-current-buffer (find-file-noselect link)
         (auto-revert-mode 1)
         (goto-char 7)
         (changed-file-question--put file changed-file-question--new)
         (should (equal (condition-case err (kill-word 1) (file-supersession (cadr err))) "File reverted"))
         (should (equal (buffer-string) changed-file-question--new)))))))

(ert-deftest changed-file-question-drops-the-edit-of-reverted-text ()
  "A file that changed once more during the revert does not revive the edit."
  (changed-file-question--visiting
   (lambda (file)
     (auto-revert-mode 1)
     (add-hook 'after-revert-hook (lambda () (changed-file-question--put file "newer\n")) nil t)
     (changed-file-question--put file changed-file-question--new)
     (should (equal (condition-case err (kill-word 1) (file-supersession (cadr err))) "File reverted"))
     (should (equal (buffer-string) changed-file-question--new))
     (should-not changed-file-question--asked))))

(ert-deftest changed-file-question-agreement-is-to-one-version ()
  "A version written after the user agreed to save over another is asked about."
  (changed-file-question--visiting
   (lambda (file)
     (insert "mine ")
     (changed-file-question--put file changed-file-question--new)
     (add-hook 'before-save-hook (lambda () (changed-file-question--put file "newer\n")) nil t)
     (save-buffer)
     (should (equal changed-file-question--asked '(save save))))))

(ert-deftest changed-file-question-a-quit-save-forgets-nothing ()
  "A version with the old time is still another one after a save is quit."
  (changed-file-question--visiting
   (lambda (file)
     (insert "mine ")
     (changed-file-question--put file changed-file-question--new)
     (cl-letf (((symbol-function 'write-region) (lambda (&rest _) (signal 'quit nil))))
       (condition-case nil (save-buffer) (quit nil)))
     (should (equal changed-file-question--asked '(save)))
     (save-buffer)
     (should (equal changed-file-question--asked '(save save))))))

(ert-deftest changed-file-question-undo-of-a-revert-is-a-change ()
  "The text from before a revert is not the file's, though its time is the same."
  (changed-file-question--visiting
   (lambda (file)
     (undo-boundary)
     (changed-file-question--put file changed-file-question--new)
     (revert-buffer t t t)
     (undo-boundary)
     (let ((last-command nil)) (undo-only))
     (should (equal (buffer-string) "alpha beta gamma\n"))
     (should (buffer-modified-p)))))

(provide 'changed-file-question-tests)
;;; changed-file-question-tests.el ends here
