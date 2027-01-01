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
  (dolist (source '(local ascii save caller lossy))
    (romacs-save-coding--visit "f" "old\n"
      (let ((latin (if (eq source 'ascii) 'us-ascii-unix 'iso-latin-1-unix)))
        (if (eq source 'ascii)
            (set-buffer-file-coding-system 'us-ascii-unix)
          (setq-local buffer-file-coding-system (if (eq source 'local) latin 'utf-8-unix)
                      save-buffer-coding-system (and (eq source 'save) latin)))
        (insert "α")
        (narrow-to-region 2 (point-max))
        (let ((before (romacs-save-coding--state file))
              (coding-system-for-write (and (eq source 'caller) latin))
              (select-safe-coding-system-function
               (if (eq source 'lossy) 'romacs-save-coding--lossy 'select-safe-coding-system)))
          (ert-info ((symbol-name source))
            (let ((failure (should-error (save-buffer))))
              (should (equal before (romacs-save-coding--state file)))
              (if (eq source 'ascii)
                  (dolist (part '("α" "U+03B1" "position 1" "us-ascii" "set-buffer-file-coding-system"))
                    (should (string-search part (error-message-string failure))))
                (romacs-save-coding--diagnostic (error-message-string failure))))))))))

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
  (pcase-dolist (`(,suffix ,program) '((".gz" "gzip") (".xz" "xz") (".bz2" "bzip2")))
    (pcase-dolist (`(,coding ,expected)
                   '((iso-latin-1-unix "\351old\n") (utf-8-dos "\303\251old\r\n")))
      (romacs-save-coding--visit (concat "f.txt" suffix) "old\n"
        (setq-local buffer-file-coding-system coding)
        (insert "é")
        (let ((select-safe-coding-system-function 'romacs-save-coding--select)
              (romacs-save-coding--questions nil))
          (save-buffer)
          (should (eq buffer-file-coding-system coding))
          (should (equal romacs-save-coding--questions (list (list (concat dir "f.txt") coding)))))
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (let ((coding-system-for-read 'no-conversion))
            (should (zerop (call-process program nil t nil "-cd" file))))
          (should (equal (buffer-string) expected)))))))

(defvar epa-inhibit)

(ert-deftest romacs-save-coding-encryption-uses-save-override ()
  (require 'epa-file)
  (pcase-dolist (`(,suffix ,regexp) '((".gpg" nil) (".secret" "\\.secret\\'")))
    (romacs-save-coding--visit "f" "old\n"
      (let* ((epa-file-name-regexp (or regexp epa-file-name-regexp))
             (file-name-handler-alist
              (if regexp
                  (cons (cons regexp 'epa-file-handler) file-name-handler-alist)
                file-name-handler-alist))
             (enc-file (concat file suffix))
             (enc-backup (concat enc-file "~"))
             (peer (make-temp-file (concat dir "peer") nil nil "café\n"))
             (other (find-file-noselect peer))
             encrypted peer-saved)
        (unwind-protect
            (progn
              (let ((epa-inhibit t) (coding-system-for-write 'no-conversion))
                (write-region "seed\n" nil enc-file nil 'silent)
                (write-region "OLD" nil enc-backup nil 'silent))
              (with-current-buffer other
                (setq-local buffer-file-coding-system 'utf-8-dos)
                (insert "é"))
              (set-visited-file-name enc-file)
              (setq-local buffer-file-coding-system 'utf-8-unix
                          save-buffer-coding-system 'iso-latin-1-unix
                          epa-file-encrypt-to nil)
              (insert "α")
              (cl-letf (((symbol-function 'epg-find-configuration) (lambda (_) '((program . "unused"))))
                        ((symbol-function 'epg-start-encrypt)
                         (lambda (_ data &rest _) (setq encrypted (epg-data-string data))))
                        ((symbol-function 'epg-wait-for-completion)
                         (lambda (_)
                           (unless peer-saved
                             (setq peer-saved t)
                             (with-current-buffer other (save-buffer)))))
                        ((symbol-function 'epg-read-output) (lambda (_) "encrypted")))
                (romacs-save-coding--diagnostic (error-message-string (should-error (save-buffer))))
                (should-not encrypted)
                (should (equal "OLD" (romacs-save-coding--bytes enc-backup)))
                (delete-char -1)
                (insert "é")
                (save-buffer))
              (should peer-saved)
              (should (equal encrypted "\351old\n"))
              (should (equal (romacs-save-coding--bytes enc-file) "encrypted"))
              (should (equal (romacs-save-coding--bytes peer) "\303\251caf\303\251\r\n"))
              (should (eq (buffer-local-value 'buffer-file-coding-system other) 'utf-8-dos)))
          (with-current-buffer other (set-buffer-modified-p nil))
          (kill-buffer other))))))

(ert-deftest romacs-save-coding-encryption-region-export-isolated ()
  (require 'epa-file)
  (romacs-save-coding--visit "f" "old\n"
    (let* ((enc-file (concat file ".gpg"))
           (export-file (concat dir "export.gpg"))
           (peer (make-temp-file (concat dir "peer") nil nil "café\n"))
           (other (find-file-noselect peer))
           (orig-backup (symbol-function 'backup-buffer))
           exported-bytes main-bytes peer-saved)
      (unwind-protect
          (progn
            (let ((epa-inhibit t) (coding-system-for-write 'no-conversion))
              (write-region "seed\n" nil enc-file nil 'silent))
            (with-current-buffer other
              (setq-local buffer-file-coding-system 'utf-8-dos)
              (insert "é"))
            (set-visited-file-name enc-file)
            (setq-local buffer-file-coding-system 'utf-8-unix
                        save-buffer-coding-system 'iso-latin-1-unix
                        epa-file-encrypt-to nil)
            (insert "é")
            (cl-letf (((symbol-function 'epg-find-configuration) (lambda (_) '((program . "unused"))))
                      ((symbol-function 'epg-encrypt-string)
                       (lambda (_ text &rest _)
                         (if (not exported-bytes)
                             (progn
                               (setq exported-bytes text)
                               (unless peer-saved
                                 (setq peer-saved t)
                                 (with-current-buffer other (save-buffer))))
                           (setq main-bytes text))
                         "encrypted"))
                      ((symbol-function 'backup-buffer)
                       (lambda (&rest args)
                         (unless exported-bytes
                           (let ((coding-system-for-write 'utf-8-unix))
                             (write-region (point-min) (point-max) export-file nil 'silent)))
                         (apply orig-backup args))))
              (save-buffer))
            (should peer-saved)
            (should (equal exported-bytes "\303\251old\n"))
            (should (equal main-bytes "\351old\n"))
            (should (equal (romacs-save-coding--bytes peer) "\303\251caf\303\251\r\n"))
            (should (eq (buffer-local-value 'buffer-file-coding-system other) 'utf-8-dos)))
        (with-current-buffer other (set-buffer-modified-p nil))
        (kill-buffer other)))))

(ert-deftest romacs-save-coding-forced-coding-keeps-unix-eol ()
  (let ((saved-default (default-value 'buffer-file-coding-system)))
    (unwind-protect
        (progn
          (setq-default buffer-file-coding-system 'utf-8-dos)
          (dolist (mode '(save caller))
            (romacs-save-coding--visit "f" "old\n"
              (setq-local buffer-file-coding-system 'utf-8-dos
                          save-buffer-coding-system (and (eq mode 'save) 'utf-8))
              (insert "é")
              (let ((coding-system-for-write (and (eq mode 'caller) 'iso-latin-1))
                    (coding-system-require-warning nil))
                (save-buffer))
              (should (equal (romacs-save-coding--bytes file)
                             (if (eq mode 'save) "\303\251old\n" "\351old\n"))))))
      (setq-default buffer-file-coding-system saved-default))))

(ert-deftest romacs-save-coding-rename-restores-lock-on-unlock-error ()
  (dolist (symlink '(nil t))
    (dolist (owned '(nil t))
      (let* ((dir (file-name-as-directory (make-temp-file "save-coding-lock-" t)))
             (real (concat dir "f"))
             (visit (if symlink (concat dir "link") real))
             (file-precious-flag t) (make-backup-files nil)
             (create-lockfiles t) (auto-mode-alist nil)
             (buffer (progn
                       (let ((coding-system-for-write 'no-conversion))
                         (write-region "old\n" nil real nil 'silent))
                       (when symlink (make-symbolic-link real visit))
                       (find-file-noselect visit)))
             (orig-unlock (symbol-function 'unlock-file))
             tripped)
        (unwind-protect
            (with-current-buffer buffer
              (setq-local require-final-newline nil)
              (insert "x")
              (unless owned (unlock-buffer))
              (should (eq owned (file-locked-p real)))
              (cl-letf (((symbol-function 'unlock-file)
                         (lambda (name)
                           (funcall orig-unlock name)
                           (when (and (not tripped) (equal (file-truename name) (file-truename real)))
                             (setq tripped t)
                             (error "Unlock callback failed")))))
                (should-error (save-buffer)))
              (should tripped)
              (should (eq owned (file-locked-p real)))
              (should (buffer-modified-p))
              (should-not (directory-files dir nil "\\.tmp"))
              (when owned (unlock-buffer)))
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)
          (delete-directory dir t))))))

(ert-deftest romacs-save-coding-rename-tolerates-malformed-lock ()
  (let* ((dir (file-name-as-directory (make-temp-file "save-coding-badlock-" t)))
         (file (concat dir "f"))
         (file-precious-flag t) (make-backup-files nil)
         (create-lockfiles t) (auto-mode-alist nil)
         (buffer (progn
                   (let ((coding-system-for-write 'no-conversion))
                     (write-region "old\n" nil file nil 'silent))
                   (find-file-noselect file))))
    (unwind-protect
        (with-current-buffer buffer
          (setq-local require-final-newline nil)
          (insert "x")
          (unlock-buffer)
          (let ((coding-system-for-write 'no-conversion))
            (write-region "malformed-lock" nil (concat dir ".#f") nil 'silent))
          (save-buffer)
          (should-not (buffer-modified-p))
          (should (equal "xold\n" (romacs-save-coding--bytes file))))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-directory dir t))))

(ert-deftest romacs-save-coding-encoder-diagnostic ()
  (dolist (coding '(iso-latin-1-unix compound-text-with-extensions-unix))
    (romacs-save-coding--visit "f" "old\n"
      (insert (string-to-multibyte "\377") "α")
      (let* ((before (romacs-save-coding--state file))
             (coding-system-for-write coding)
             (message (error-message-string (should-error (save-buffer)))))
        (should (equal before (romacs-save-coding--state file)))
        (if (eq coding 'iso-latin-1-unix)
            (progn
              (should (string-search "U+03B1" message))
              (should (string-search "position 2" message)))
          (should (string-search "pre-write-conversion" message))
          (should-not (string-search "position" message)))))))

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
  (dolist (raw '(nil t))
    (romacs-save-coding--visit "main" "old\n"
      (let* ((peer (make-temp-file (concat dir "peer") nil nil "café\n"))
             (other (find-file-noselect peer))
             (lock (symbol-function 'lock-file)) done)
        (unwind-protect
            (progn
              (with-current-buffer other
                (setq-local buffer-file-coding-system 'utf-8-dos)
                (insert "é"))
              ;; Ignoring the outer override would preserve the DOS newlines.
              (setq-local buffer-file-coding-system 'utf-8-dos
                          save-buffer-coding-system (unless raw 'iso-latin-1-unix))
              (insert "é")
              (cl-letf (((symbol-function 'lock-file)
                         (lambda (&rest args)
                           (unless done
                             (setq done t)
                             (with-current-buffer other (save-buffer)))
                           (apply lock args))))
                (let ((coding-system-for-write (and raw 'no-conversion))) (save-buffer)))
              (should done)
              (should (equal (romacs-save-coding--bytes file) (if raw "\303\251old\n" "\351old\n")))
              (should (equal (romacs-save-coding--bytes peer) "\303\251caf\303\251\r\n"))
              (should (eq (buffer-local-value 'buffer-file-coding-system other) 'utf-8-dos)))
          (with-current-buffer other (set-buffer-modified-p nil))
          (kill-buffer other))))))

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

(ert-deftest romacs-save-coding-unwind-owns-only-new-locks ()
  (dolist (exit '(error throw))
    (dolist (owned '(nil t))
      (romacs-save-coding--visit "f" "old\n"
        (setq-local buffer-file-coding-system 'utf-8-unix)
        (insert "é")
        (let ((create-lockfiles t) (backup-by-copying t)
              (lock (symbol-function 'lock-file)) locked
              (select-safe-coding-system-function 'romacs-save-coding--select))
          (when owned (lock-buffer))
          (should (eq owned (file-locked-p file)))
          (cl-letf (((symbol-function 'lock-file)
                     (lambda (name)
                       (prog1 (funcall lock name)
                         (setq locked (file-locked-p file))
                         (insert "α"))))
                    ((symbol-function 'romacs-save-coding--select)
                     (lambda (&rest _)
                       (cond ((not locked) 'utf-8-unix)
                             ((eq exit 'throw) (throw 'cancel-save 'canceled))
                             (t (user-error "Recheck failed"))))))
            (if (eq exit 'throw)
                (should (eq 'canceled (catch 'cancel-save (save-buffer) 'saved)))
              (should (equal "Recheck failed"
                             (error-message-string (should-error (save-buffer) :type 'user-error))))))
          (should (eq t locked))
          (should (eq owned (file-locked-p file)))
          (should (buffer-modified-p))
          (should (equal "old\n" (romacs-save-coding--bytes file)))
          (should-not (directory-files dir nil "\\.tmp"))
          (when owned (unlock-buffer)))))))

(ert-deftest romacs-save-coding-accepts-late-edit-and-nested-save ()
  (dolist (stage '(backup-buffer lock-file))
    (dolist (nested '(nil t))
      (romacs-save-coding--visit "f" "old\n"
        (setq-local buffer-file-coding-system 'utf-8-unix)
        (insert "é")
        (let ((create-lockfiles t) (backup-by-copying t)
              (original (symbol-function stage)) edited reentered)
          (cl-letf (((symbol-function stage)
                     (lambda (&rest args)
                       (prog1 (apply original args)
                         (unless edited
                           (setq edited t)
                           (insert "α")
                           (setq-local buffer-file-coding-system 'utf-8-dos)
                           (when nested
                             (save-buffer)
                             (setq reentered (not (buffer-modified-p)))))))))
            (save-buffer))
          (should edited)
          (should (eq nested reentered))
          (should (equal "\303\251\316\261old\r\n" (romacs-save-coding--bytes file)))
          (should (eq buffer-file-coding-system 'utf-8-dos))
          (should-not (directory-files dir nil "\\.tmp"))
          (when nested (should-not (buffer-modified-p))))))))

;;; romacs-save-coding-tests.el ends here
