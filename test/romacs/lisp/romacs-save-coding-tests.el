;;; romacs-save-coding-tests.el --- Coding before backup -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-remote)
(require 'romacs-agent-tools)

(defun romacs-save-coding--bytes (name)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally (file-local-name name))
    (buffer-string)))

(defmacro romacs-save-coding--visit (name bytes &rest body)
  "Visit NAME containing BYTES with an old backup, for both kinds of save."
  (declare (indent 2))
  `(dolist (file-precious-flag '(nil t))
     (let* ((dir (file-name-as-directory (make-temp-file "save-coding-" t)))
            (file (concat dir ,name))
            (backup (concat file "~"))
            (version-control 'never) (backup-directory-alist nil)
            (make-backup-files t) (create-lockfiles nil)
            (backup-enable-predicate nil) (auto-mode-alist nil)
            (buffer (progn
                      (let ((coding-system-for-write 'no-conversion))
                        (write-region ,bytes nil file nil 'silent)
                        (write-region "OLD" nil backup nil 'silent))
                      (find-file-noselect file))))
       (unwind-protect
           (with-current-buffer buffer
             (setq-local backup-inhibited nil require-final-newline nil)
             (ert-info ((format "rename=%S" file-precious-flag)) ,@body))
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer)
         (delete-directory dir t)))))

(defun romacs-save-coding--state (file)
  (list (romacs-save-coding--bytes file)
        (file-attribute-file-identifier (file-attributes file))
        (romacs-save-coding--bytes (concat file "~"))
        buffer-backed-up (buffer-modified-p) buffer-file-coding-system
        save-buffer-coding-system (buffer-string)
        (directory-files (file-name-directory file))))

(defun romacs-save-coding--diagnostic (message)
  (dolist (part '("α" "U+03B1" "position 1" "iso-latin-1" "set-buffer-file-coding-system"))
    (should (string-search part message))))

(defun romacs-save-coding--lossy (&rest _)
  'iso-latin-1-unix)

(ert-deftest romacs-save-coding-refuses-before-backup ()
  (dolist (source '(local save caller lossy))
    (romacs-save-coding--visit "f" "old\n"
      (let ((latin 'iso-latin-1-unix))
        (setq-local buffer-file-coding-system (if (eq source 'local) latin 'utf-8-unix)
                    save-buffer-coding-system (and (eq source 'save) latin))
        (insert "α")
        (narrow-to-region 2 (point-max))
        (let ((before (romacs-save-coding--state file))
              (coding-system-for-write (and (eq source 'caller) latin))
              (select-safe-coding-system-function
               (if (eq source 'lossy) 'romacs-save-coding--lossy 'select-safe-coding-system)))
          (ert-info ((symbol-name source))
            (let ((failure (should-error (save-buffer))))
              (should (equal before (romacs-save-coding--state file)))
              (romacs-save-coding--diagnostic (error-message-string failure)))))))))

(defvar userlock-inhibit-questions)

(ert-deftest romacs-save-coding-refuses-without-a-prompt ()
  "Each guard alone suffices, even outside the agent file tool."
  (dolist (guard '(batch inhibit agent))
    (romacs-save-coding--visit "f" "caf\351\n"
      (insert "α")
      (let ((noninteractive (eq guard 'batch))
            (inhibit-interaction (eq guard 'inhibit))
            (userlock-inhibit-questions (eq guard 'agent))
            (before (romacs-save-coding--state file)))
        (romacs-save-coding--diagnostic (error-message-string (should-error (save-buffer))))
        (should (equal before (romacs-save-coding--state file)))))))

(ert-deftest romacs-save-coding-agent-rolls-back ()
  (romacs-save-coding--visit "f" "caf\351\n"
    (let* ((before (romacs-save-coding--state file))
           (args (romacs-mcp--object "path" file "text" "α\n" "save" t))
           (params (romacs-mcp--object "name" "romacs_file_write" "arguments" args))
           (noninteractive nil)
           (reply (romacs-mcp--call params nil)))
      (should (eq t (gethash "isError" reply)))
      (should (equal before (romacs-save-coding--state file)))
      (romacs-save-coding--diagnostic (gethash "text" (aref (gethash "content" reply) 0))))))

(ert-deftest romacs-save-coding-preserves-lossless-choices ()
  (pcase-dolist (`(,coding ,text ,expected ,forced)
                 `((iso-latin-1-dos "é\n" "\351\r\n")
                   (iso-latin-1-unix ,(string-to-multibyte "\377") "\377" utf-8-unix)
                   (iso-latin-1-unix "α\n" "\316\261\n" switch)
                   (iso-latin-1-unix ";; -*- coding: utf-8 -*-\nα" ";; -*- coding: utf-8 -*-\n\316\261")
                   (undecided-unix "α" "\316\261")))
    (romacs-save-coding--visit "f" "old"
      (setq-local buffer-file-coding-system coding)
      (erase-buffer)
      (insert text)
      (when (eq forced 'switch) (set-buffer-file-coding-system 'utf-8-unix))
      (let ((coding-system-for-write (and (eq forced 'utf-8-unix) forced))) (save-buffer))
      (should-not (buffer-modified-p))
      (should (equal expected (romacs-save-coding--bytes file)))
      (should (equal "old" (romacs-save-coding--bytes backup))))))

(defvar romacs-save-coding--questions nil)

(defun romacs-save-coding--select (from to coding accept name)
  (push (list name coding) romacs-save-coding--questions)
  (select-safe-coding-system from to coding accept name))

(ert-deftest romacs-save-coding-compressed-latin ()
  (romacs-save-coding--visit "f.txt.gz" "old\n"
    (setq-local buffer-file-coding-system 'iso-latin-1-unix)
    (insert "é")
    (let ((select-safe-coding-system-function 'romacs-save-coding--select)
          (romacs-save-coding--questions nil))
      (save-buffer)
      (should (equal romacs-save-coding--questions
                     (list (list (concat dir "f.txt") 'iso-latin-1-unix)))))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (let ((coding-system-for-read 'no-conversion))
        (should (zerop (call-process "gzip" nil t nil "-cd" file))))
      (should (equal (buffer-string) "\351old\n")))))

(ert-deftest romacs-save-coding-selects-once ()
  (dolist (host '("" "/mock:h:"))
    (dolist (prefix '(nil t))
      (romacs-save-coding--visit "f" "caf\351\n"
        (let* ((target (concat host file))
               (visitor (if (equal host "") buffer (find-file-noselect target)))
               (make-backup-files nil))
          (unwind-protect
              (with-current-buffer visitor
                (insert "é")
                (let* ((romacs-save-coding--questions nil)
                       (select-safe-coding-system-function 'romacs-save-coding--select)
                       (coding-system-for-write (and prefix 'iso-latin-1-unix))
                       (coding-system-require-warning prefix))
                  (save-buffer)
                  (should (equal romacs-save-coding--questions
                                 (list (list target (if prefix '(t iso-latin-1-unix) 'iso-latin-1-unix)))))
                  (should (equal (romacs-save-coding--bytes file) "\351caf\351\n"))))
            (unless (eq visitor buffer)
              (with-current-buffer visitor (set-buffer-modified-p nil))
              (kill-buffer visitor))))))))

(ert-deftest romacs-save-coding-nested-lock-save ()
  (romacs-save-coding--visit "main" "old\n"
    (let* ((peer (make-temp-file (concat dir "peer") nil nil "café\n"))
           (other (find-file-noselect peer))
           (lock (symbol-function 'lock-file)) done)
      (unwind-protect
          (progn
            (with-current-buffer other (insert "é"))
            (setq-local save-buffer-coding-system 'iso-latin-1-unix)
            (insert "é")
            (cl-letf (((symbol-function 'lock-file)
                       (lambda (&rest args)
                         (unless done
                           (setq done t)
                           (with-current-buffer other (save-buffer)))
                         (apply lock args))))
              (save-buffer))
            (should done)
            (should (equal (romacs-save-coding--bytes file) "\351old\n"))
            (should (equal (romacs-save-coding--bytes peer) "\303\251caf\303\251\n"))
            (should (eq (buffer-local-value 'buffer-file-coding-system other) 'utf-8-unix)))
        (with-current-buffer other (set-buffer-modified-p nil))
        (kill-buffer other)))))

(ert-deftest romacs-save-coding-rechecks-edited-text ()
  (dolist (stage '(backup-buffer lock-file))
    (romacs-save-coding--visit "f" "caf\351\n"
      (let ((original (symbol-function stage)) (backup-by-copying t)
            (select-safe-coding-system-function 'romacs-save-coding--select)
            (romacs-save-coding--questions nil) edited)
        (insert "é")
        (cl-letf (((symbol-function stage)
                   (lambda (&rest args)
                     (prog1 (apply original args)
                       (unless edited (setq edited t) (goto-char 1) (insert "α"))))))
          (romacs-save-coding--diagnostic (error-message-string (should-error (save-buffer)))))
        (should edited)
        (should (= (length romacs-save-coding--questions) 2))
        (should (buffer-modified-p))
        (should (equal (romacs-save-coding--bytes file) "caf\351\n"))
        (should-not (directory-files dir nil "\\.tmp"))))))

;;; romacs-save-coding-tests.el ends here
