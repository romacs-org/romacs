;;; secret-writers-tests.el --- What reaches a file of text marked secret  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; The ways a password copied from the store, or a decrypted buffer's text,
;; reaches a file the user never asked to hold it.  savehist and the session
;; image have their own tests (savehist-secrets-tests.el, warm-restart-tests.el).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'bookmark)
(require 'desktop)
(require 'comint)
(require 'shell)
(require 'org)
(require 'org-crypt)
(require 'esh-mode)
(require 'em-hist)
(require 'epa-file)
(require 'romacs-pass)

(defun secret-writers-tests--secret (&rest properties)
  "A password marked as the store marks it, with PROPERTIES too."
  (apply #'propertize "hunter2" 'romacs-secret t properties))

(defun secret-writers-tests--answer (&rest texts)
  "The minibuffer's answer once TEXTS were inserted into it."
  (with-temp-buffer
    (cl-letf (((symbol-function 'romacs--recursive-edit-1) (lambda () (apply #'insert texts))))
      (romacs--minibuf-read-input (current-buffer) "Run: " (make-sparse-keymap) nil 0 nil))))

(ert-deftest secret-writers-a-minibuffer-answer-keeps-a-secrets-mark ()
  (let ((answer (secret-writers-tests--answer "mysql -p" (secret-writers-tests--secret 'face 'bold))))
    (should (equal answer "mysql -phunter2"))
    (should (equal-including-properties answer (propertize "mysql -phunter2" 'romacs-secret t))))
  ;; Any other answer is plain text, as ever.
  (should (equal-including-properties (secret-writers-tests--answer (propertize "ls" 'face 'bold)) "ls")))

(defun secret-writers-tests--marked ()
  "The marked text of the current buffer."
  (mapconcat (lambda (i) (if (get-text-property i 'romacs-secret) (string (char-after i)) ""))
             (number-sequence (point-min) (1- (point-max))) ""))

(defun secret-writers-tests--type (text)
  "Type TEXT at point, key by key."
  (dolist (last-command-event (string-to-list text)) (self-insert-command 1)))

(ert-deftest secret-writers-text-typed-after-a-secret-is-none ()
  ;; After a minibuffer answer and after what the password store and a
  ;; decrypted file's buffer hand out.
  (dolist (secret (list (secret-writers-tests--answer "a" (secret-writers-tests--secret))
                        (romacs-pass--secret (copy-sequence "ahunter2"))
                        (epa-file--mark-secret (copy-sequence "ahunter2"))))
    (dolist (put (list #'insert (lambda (text) (kill-new text) (yank))))
      (with-temp-buffer
        (insert "x")
        (funcall put secret)
        (secret-writers-tests--type "typed")
        (should (equal (buffer-string) "xahunter2typed"))
        (should (equal (secret-writers-tests--marked) "ahunter2"))))))

;; A second handler, as gzip's, reads the decrypted bytes from a file.
(defun secret-writers-tests--fail (&rest _)
  "Fail with a quit pending, as when C-g arrives before the cleanup."
  (let ((inhibit-quit t)) (setq quit-flag t) (signal 'file-error '("refused"))))
(put 'secret-writers-tests--fail 'operations '(insert-file-contents))

(ert-deftest secret-writers-a-decrypted-file-leaves-no-copy-behind ()
  (let ((temporary-file-directory (file-name-as-directory (make-temp-file "secret-writers-" t)))
        (inhibit-quit t) ended)
    (unwind-protect
        (cl-letf (((symbol-function 'epg-decrypt-file) (lambda (&rest _) "hunter2")))
          (with-temp-buffer
            (condition-case nil
                (let ((inhibit-quit nil)
                      (file-name-handler-alist '(("\\.inner\\'" . secret-writers-tests--fail))))
                  (epa-file-insert-file-contents "~/notes.inner.gpg"))
              ((quit file-error) (setq quit-flag nil ended (buffer-string)))))
          (should (equal ended ""))
          (should-not (directory-files temporary-file-directory nil directory-files-no-dot-files-regexp)))
      (delete-directory temporary-file-directory t))))

(ert-deftest secret-writers-decrypted-region-keeps-its-mark-through-copy ()
  (require 'epa)
  (let ((file (make-temp-file "region"))
        (kill-ring nil) (kill-ring-yank-pointer nil)
        (interprogram-cut-function nil) (interprogram-paste-function nil)
        (epa-replace-original-text t))
    (unwind-protect
        ;; SMELL(test-stub): only the external decryption is replaced.
        (cl-letf (((symbol-function 'epg-decrypt-string) (lambda (_context _cipher) "private-value")))
          (with-temp-buffer
            (insert "note\n-----BEGIN PGP MESSAGE-----\nexample\n-----END PGP MESSAGE-----")
            (set-mark (point-min))
            (call-interactively #'epa-decrypt-armor-in-region)
            (should (equal (buffer-string) "note\nprivate-value"))
            (copy-region-as-kill (point-min) (point-max)))
          (with-temp-buffer
            (yank)
            (write-region (point-min) (point-max) file nil 'silent)
            (should (equal (secret-writers-tests--marked) "private-value")))
          (with-temp-buffer
            (insert-file-contents file)
            (should (equal (buffer-string) "note\nprivate-value"))))
      (delete-file file))))

(ert-deftest secret-writers-decrypted-smime ()
  (require 'mm-view)
  (require 'mml-smime)
  (let ((mm-security-handle (list (copy-sequence "application/pkcs7-mime")))
        (mml-smime-use 'epg))
    (with-temp-buffer
      (insert (base64-encode-string "example"))
      (let ((handle (list (current-buffer) '("application/pkcs7-mime"))))
        (with-temp-buffer
          ;; SMELL(test-stub): the test has no certificates or real mail.
          (cl-letf (((symbol-function 'epg-decrypt-string) (lambda (_context _part) "private-value\r\n")))
            (mm-view-pkcs7-decrypt handle))
          (should (equal (buffer-string) "private-value\n"))
          (should (equal (secret-writers-tests--marked) (buffer-string))))))))

(ert-deftest secret-writers-decrypted-pgp-mime ()
  (require 'mml2015)
  (require 'romacs-mail-message)
  (dolist (plain (list "Content-Type: text/plain\r\n\r\nprivate-value\r\n"
                       (concat "Content-Type: text/html\r\nContent-Transfer-Encoding: base64\r\n\r\n"
                               (base64-encode-string "<p>private-value</p>"))))
    (dolist (backend '(epg mailcrypt))
      (let ((mml2015-use backend) (mm-decrypt-option 'always) handles
            (mml2015-decrypt-function
             (lambda () (erase-buffer) (insert (string-replace "\r\n" "\n" plain)) '(t))))
        (with-temp-buffer
          (insert "Content-Type: multipart/encrypted; protocol=\"application/pgp-encrypted\"; boundary=x\n\n"
                  "--x\nContent-Type: application/pgp-encrypted\n\nVersion: 1\n"
                  "--x\nContent-Type: application/octet-stream\n\nexample\n--x--\n")
          (unwind-protect
              ;; SMELL(test-stub): supply the plaintext returned by GPG.
              (cl-letf (((symbol-function 'epg-decrypt-string) (lambda (_context _part) plain)))
                (setq handles (mm-dissect-buffer t))
                (let ((body (plist-get (romacs-mail-show--extract-parts handles) :text)))
                  (should (string-search "private-value" body))
                  (with-temp-buffer
                    (romacs-mail-show--insert-body body)
                    (should (string-search "private-value" (secret-writers-tests--marked))))))
            (when handles (mm-destroy-parts handles))))))))

;; A copy that skips the buffer's filter, as a rectangle's, has the mark too.
(ert-deftest secret-writers-text-typed-in-a-decrypted-file-is-secret ()
  (with-temp-buffer
    (epa-file-decode-and-insert "ahunter2" "notes.gpg" nil nil nil nil)
    (dolist (mode (list #'ignore #'text-mode #'text-mode))
      (funcall mode)
      (goto-char (point-max))
      (secret-writers-tests--type "typed"))
    (should (equal (secret-writers-tests--marked) "ahunter2typedtypedtyped"))
    (let ((copy (buffer-substring (- (point-max) 5) (point-max))))
      (with-temp-buffer
        (insert copy)
        (secret-writers-tests--type "after")
        (should (equal (secret-writers-tests--marked) "typed"))))))

(defmacro secret-writers-tests--with-decrypted-entry (&rest body)
  "Run BODY in an Org buffer of two plain entries around a decrypted one."
  `(with-temp-buffer
     (org-mode)
     (insert "* before\nopen notes, long enough\n* secret :crypt:\n-----BEGIN PGP MESSAGE-----\nblob\n"
             "-----END PGP MESSAGE-----\n* after\nmore open notes, long enough\n")
     (goto-char (point-min))
     (search-forward "* secret")
     (cl-letf (((symbol-function 'epg-make-context) #'ignore)
               ((symbol-function 'epg-decrypt-string) (lambda (&rest _) "hunter2 and more\n"))
               ((symbol-function 'org-crypt-key-for-heading) #'ignore))
       (org-decrypt-entry))
     ,@body))

(ert-deftest secret-writers-a-bookmark-file-has-no-text-of-a-decrypted-buffer ()
  (secret-writers-tests--with-decrypted-entry
   (org-mode)
   (goto-char (point-min))
   (search-forward "and more")
   (secret-writers-tests--type " confidential data, typed")
   (let ((file (make-temp-file "secret-writers-")) (bookmark-alist nil) (bookmark-save-flag nil)
         (bookmark-watch-bookmark-file nil) (bookmark-alist-modification-count 0) (bookmarks-already-loaded t)
         (position (- (point) 18)))
     (unwind-protect
         (progn
           (setq buffer-file-name "/nowhere/notes.org")
           (goto-char position)
           (bookmark-set "typed")
           (goto-char (+ (point-min) 20))
           (with-current-buffer (make-indirect-buffer (current-buffer) " *secret-writers indirect*")
             (goto-char position)
             (should-not (alist-get 'front-context-string (bookmark-make-record-default t)))
             (kill-buffer))
           (bookmark-write-file file)
           (with-temp-buffer
             (insert-file-contents file)
             (should (search-forward (format "(position . %d)" position)))
             (goto-char (point-min))
             (should-not (re-search-forward "hunter2\\|confid\\|typed," nil t))))
       (setq buffer-file-name nil)
       (set-buffer-modified-p nil)
       (delete-file file)))))

(ert-deftest secret-writers-a-bookmark-takes-no-context-from-secret-text ()
  (with-temp-buffer
    (insert (make-string 40 ?a) (secret-writers-tests--secret) (make-string 40 ?b))
    (let ((contexts (lambda (position)
                      (goto-char position)
                      (let ((record (bookmark-make-record-default t)))
                        (list (alist-get 'rear-context-string record) (alist-get 'front-context-string record))))))
      (should (equal (funcall contexts 41) (list (make-string 16 ?a) nil)))
      (should (equal (funcall contexts 48) (list nil (make-string 16 ?b))))
      (should (equal (funcall contexts 20) (list (make-string 16 ?a) (make-string 16 ?a)))))))

(ert-deftest secret-writers-a-desktop-file-has-stars ()
  (let ((marker (point-marker)))
    ;; A property that cannot be read makes the desktop drop them all.
    (dolist (secret (list (secret-writers-tests--secret) (secret-writers-tests--secret 'at marker)))
      (dolist (value (list secret (list (cons ?a secret)) (vector "x" secret)))
        (let ((text (desktop-value-to-string value)))
          (should-not (string-search "hunter2" text))
          (should (string-search "*******" text)))))
    (should (equal (desktop-value-to-string (propertize "plain" 'at marker)) "\"plain\""))
    ;; Bytes and characters that are not secret read back as a plain copy's do.
    (dolist (text (list (unibyte-string 65 255 66 128) "aλb\377" "λ\\\"\n"))
      (let ((marked (propertize text 'at marker)) (starred (copy-sequence text)))
        (should (equal (read (desktop-value-to-string marked)) text))
        (put-text-property 1 2 'romacs-secret t marked)
        (aset starred 1 ?*)
        (should (equal (desktop-value-to-string marked) (desktop-value-to-string starred)))))))

(defun secret-writers-tests--ring ()
  "A history ring of two commands with one that holds a secret between."
  (let ((ring (make-ring 5)))
    (dolist (input (list "first" (concat "mysql -p" (secret-writers-tests--secret)) "last")) (ring-insert ring input))
    ring))

(ert-deftest secret-writers-a-shell-history-file-leaves-the-command-out ()
  (let ((file (make-temp-file "secret-writers-")))
    (unwind-protect
        (dolist (write (list (lambda ()
                               (let ((comint-input-ring-file-name file) (comint-input-ring-separator "\n")
                                     (comint-input-ring (secret-writers-tests--ring)))
                                 (comint-write-input-ring)))
                             (lambda ()
                               (let ((eshell-history-ring (secret-writers-tests--ring)) (eshell-hist--new-items 3))
                                 (eshell-write-history file)))))
          (funcall write)
          (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) "first\nlast\n")))
      (delete-file file))))

(defun secret-writers-tests--sent (send)
  "Type two commands, one with a secret pasted into it, calling SEND after each."
  (dolist (command (list "true" (list "echo " (secret-writers-tests--secret)) "false"))
    (goto-char (point-max))
    (apply #'insert (ensure-list command))
    (funcall send)))

(ert-deftest secret-writers-a-command-sent-in-a-shell-keeps-its-mark ()
  ;; From the buffer it is typed in to the history file.
  (let ((file (make-temp-file "secret-writers-")) process)
    (unwind-protect
        (progn
          (with-temp-buffer
            (setq process (make-pipe-process :name "secret-writers" :buffer (current-buffer) :noquery t))
            (comint-mode)
            (secret-writers-tests--sent #'comint-send-input)
            (should (= (ring-length comint-input-ring) 3))
            (let ((comint-input-ring-file-name file)) (comint-write-input-ring)))
          (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) "true\nfalse\n"))
          (with-temp-buffer
            (setq-local eshell-history-ring (make-ring 5) eshell-hist--new-items 0
                        eshell-last-input-start (point-marker) eshell-last-input-end (point-marker))
            (secret-writers-tests--sent
             (lambda ()
               (insert "\n")
               (set-marker eshell-last-input-end (point))
               (eshell-add-to-history)
               (set-marker eshell-last-input-start (point))))
            (should (= (ring-length eshell-history-ring) 3))
            (eshell-write-history file))
          (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) "true\nfalse\n")))
      (when process (delete-process process))
      (delete-file file))))

(defun secret-writers-tests--file-text (write)
  "What the function WRITE put in the file it is given."
  (let ((file (make-temp-file "secret-writers-")))
    (unwind-protect
        (progn (funcall write file) (with-temp-buffer (insert-file-contents file) (buffer-string)))
      (delete-file file))))

(ert-deftest secret-writers-a-shell-command-restored-or-sent-again-keeps-its-mark ()
  (dolist (mode (list #'comint-mode #'shell-mode))
    (dolist (prompt-regexp '(nil t))
      (with-temp-buffer
        (let ((process (make-pipe-process :name "secret-writers" :buffer (current-buffer) :noquery t))
              (comint-use-prompt-regexp prompt-regexp))
          (unwind-protect
              (progn
                (funcall mode)
                (setq-local comint-input-ignoredups nil)
                (insert "true")
                (comint-send-input)
                (insert "echo " (secret-writers-tests--secret))
                (comint-previous-input 1)
                (comint-next-input 1)
                (should (string-suffix-p "echo hunter2" (buffer-string)))
                (comint-send-input)
                ;; From the line it was sent from.
                (goto-char (point-min))
                (search-forward "echo hunt")
                (comint-send-input)
                (should (= (ring-length comint-input-ring) 3))
                (should (equal (secret-writers-tests--file-text
                                (lambda (file) (let ((comint-input-ring-file-name file)) (comint-write-input-ring))))
                               "true\n")))
            (delete-process process)))))))

(ert-deftest secret-writers-an-eshell-command-restored-or-sent-again-keeps-its-mark ()
  (let ((eshell-directory-name (make-temp-file "secret-writers-" t)) (eshell-history-append nil)
        (eshell-expand-input-functions (list #'eshell-expand-history-references)))
    (unwind-protect
        (with-temp-buffer
          (eshell-mode)
          (setq-local eshell-hist-ignoredups nil)
          (let ((send (lambda (&rest texts) (goto-char (point-max)) (apply #'insert texts) (eshell-send-input))))
            (funcall send "echo open")
            (goto-char (point-max))
            (insert "echo " (secret-writers-tests--secret))
            (eshell-previous-input 1)
            ;; As a history search that wraps does.
            (eshell-goto-history nil)
            (should (string-suffix-p "echo hunter2" (buffer-string)))
            (eshell-send-input)
            ;; From the line it was sent from, and by a history reference.
            (goto-char (point-min))
            (search-forward "echo hunt")
            (eshell-send-input)
            (funcall send "echo !echo:1")
            (should (string-search "echo hunter2" (ring-ref eshell-history-ring 0)))
            ;; Put back when its expansion failed, then mended.
            (funcall send "echo !none " (secret-writers-tests--secret))
            (goto-char eshell-last-output-end)
            (search-forward "!none")
            (replace-match "mended")
            (funcall send)
            (should (string-search "mended hunter2" (ring-ref eshell-history-ring 0)))
            ;; And when the command itself could not be run.
            (cl-letf (((symbol-function 'eshell-invoke-directly-p) (lambda (&rest _) (error "No"))))
              (funcall send "echo run " (secret-writers-tests--secret)))
            (should (string-suffix-p "echo run hunter2" (buffer-string)))
            (funcall send)
            (should (= (ring-length eshell-history-ring) 7))
            (should (equal (secret-writers-tests--file-text #'eshell-write-history) "echo open\n"))))
      (delete-directory eshell-directory-name t))))

(provide 'secret-writers-tests)
;;; secret-writers-tests.el ends here
