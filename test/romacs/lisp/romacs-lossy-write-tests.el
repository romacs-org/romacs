;;; romacs-lossy-write-tests.el --- A file write never replaces a character -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; A coding system that lacks a character makes `encode-coding-string' put a
;; space or "?" in its place.  A file would lose text that way, so a write
;; fails before it touches the file, on this host and on a remote one.

(require 'ert)
(require 'cl-lib)
(require 'romacs-remote)

(defconst romacs-lossy-write-tests--hosts '("" "/mock:h:"))

(defvar romacs-lossy-write-tests--selected nil
  "Function the coding choice runs in the buffer, for its effect.")

(defun romacs-lossy-write-tests--select (_from _to coding &rest _)
  "Accept CODING, or the one it is a list with, whatever the text holds."
  (when romacs-lossy-write-tests--selected (funcall romacs-lossy-write-tests--selected))
  (or (car-safe coding) coding))

(defmacro romacs-lossy-write-tests--with-file (&rest body)
  "BODY with `file' naming a new local file that holds \"old\"."
  `(let* ((dir (make-temp-file "lossy-write-" t))
          (file (expand-file-name "f" dir))
          (make-backup-files nil))
     (unwind-protect
         (progn (write-region "old" nil file nil 'silent) ,@body)
       (delete-directory dir t))))

(defun romacs-lossy-write-tests--bytes (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun romacs-lossy-write-tests--refusal (write)
  "The message of the error that calling WRITE signals, or nil."
  (condition-case err (progn (funcall write) nil)
    (error (error-message-string err))))

(ert-deftest romacs-lossy-write-leaves-the-file-alone ()
  "A string, a region and a buffer, over a file and to a new name."
  (romacs-lossy-write-tests--with-file
   (let ((real (symbol-function 'romacs--remote-write-file)) (sent 0))
     (cl-letf (((symbol-function 'romacs--remote-write-file)
                (lambda (&rest args) (cl-incf sent) (apply real args))))
       (dolist (host romacs-lossy-write-tests--hosts)
         (dolist (coding '(iso-latin-1-unix us-ascii-unix))
           (dolist (span '(("aα\n" nil) (2 4) (nil nil)))
             (dolist (target (list file (concat file "-new")))
               (let* ((coding-system-for-write coding)
                      (message
                       (romacs-lossy-write-tests--refusal
                        (lambda ()
                          (with-temp-buffer
                            (insert "xaα\n")
                            (write-region (car span) (cadr span) (concat host target) nil 'silent))))))
                 (ert-info ((format "%s%s %s %S" host target coding span))
                   (should message)
                   (should (string-search (symbol-name coding) message))
                   (should (string-search "U+03B1" message))
                   (should (equal (romacs-lossy-write-tests--bytes file) "old"))
                   (should-not (file-exists-p (concat file "-new")))))))))
       (should (= sent 0))))))

(ert-deftest romacs-utf16-exact-file-position-inside-a-unit ()
  "An odd offset or surrogate midpoint refers to the enclosing character."
  (with-temp-buffer
    (insert "ab")
    (should (= (filepos-to-bufferpos 3 'exact 'utf-16le-unix) 2))
    (should (= (filepos-to-bufferpos 5 'exact 'utf-16be-with-signature-unix) 2))
    (erase-buffer)
    (insert "😀a")
    (should (= (filepos-to-bufferpos 2 'exact 'utf-16le-unix) 1))
    (should (= (filepos-to-bufferpos 3 'exact 'utf-16le-unix) 1))
    (should (= (filepos-to-bufferpos 4 'exact 'utf-16le-unix) 2))
    (erase-buffer)
    (insert (char-to-string #xd83d) "a")
    (should (= (filepos-to-bufferpos 2 'exact 'utf-16le-unix) 2))))

(ert-deftest romacs-lossy-write-utf16-incomplete-units ()
  "Keep lone surrogates intact and never expand an odd byte on save."
  (romacs-lossy-write-tests--with-file
   (pcase-dolist (`(,coding ,bytes)
                  '((utf-16le-unix "A\0=\330B\0\0\336=\330")
                    (utf-16be-with-signature-unix "\376\377\0A\330=\0B\336\0\330=")))
     (let ((coding-system-for-write 'no-conversion))
       (write-region bytes nil file nil 'silent))
     (with-temp-buffer
       (let ((coding-system-for-read coding) (coding-system-for-write coding))
         (insert-file-contents file)
         (should (equal (string-to-list (buffer-string)) '(65 #xd83d 66 #xde00 #xd83d)))
         (write-region (point-min) (point-max) file nil 'silent)
         (should (equal (romacs-lossy-write-tests--bytes file) bytes))
         (should-error (decode-coding-string (concat bytes "b") coding))
         (let ((odd (decode-coding-string (concat bytes "\377") coding)))
           (should-error (write-region odd nil file nil 'silent))
           (should (equal (romacs-lossy-write-tests--bytes file) bytes))))))))

(ert-deftest romacs-lossy-write-is-refused-by-every-encoder ()
  "Each kind of coding system writes what it has and refuses the rest."
  (romacs-lossy-write-tests--with-file
   ;; A raw byte is no character that UTF-16 has, but the others keep it.
   (pcase-dolist (`(,coding ,held ,lacking)
                  `((iso-latin-1-unix "é\377" "😀") (koi8-r-unix "я\377" "😀") (euc-jp-unix "α\377" "😀")
                    (iso-2022-jp-unix "α" "😀") (iso-safe-unix "a" "α") (emacs-mule-unix "α\377" "😀")
                    (shift_jis-unix "α\377" "😀") (big5-unix "α\377" "😀") (utf-16le-unix "α😀" "\377")
                    ;; A row of JIS X 0213 plane 2 that Shift JIS has no codes for.
                    (shift_jis-2004-unix "価α" ,(string #x15005e))
                    ;; EUC reads back no escape to another charset, ISO-2022-JP does.
                    (euc-jp-unix "価格 100" "¥") (euc-tw-unix "中" "㐀") (iso-2022-jp-unix "価格 ¥100" "😀")))
     (let ((coding-system-for-write coding)
           (held (string-to-multibyte held)) (lacking (string-to-multibyte lacking)))
       (ert-info ((symbol-name coding))
         (write-region held nil file nil 'silent)
         (should (equal (romacs-lossy-write-tests--bytes file) (encode-coding-string held coding)))
         (should (romacs-lossy-write-tests--refusal
                  (lambda () (write-region (concat held lacking) nil file nil 'silent))))
         (should (equal (romacs-lossy-write-tests--bytes file) (encode-coding-string held coding))))))))

(defun romacs-lossy-write-tests--written (text coding forced from-buffer target)
  "The bytes TARGET holds once TEXT is written in CODING, and the coding used.
CODING is FORCED, or else the buffer's own.  FROM-BUFFER writes TEXT from a
buffer that is unibyte if TEXT is."
  (with-temp-buffer
    (when from-buffer
      (set-buffer-multibyte (multibyte-string-p text))
      (insert text))
    (setq buffer-file-coding-system (if forced 'utf-8-unix coding))
    (let ((coding-system-for-write (and forced coding))
          (select-safe-coding-system-function 'romacs-lossy-write-tests--select))
      (write-region (if from-buffer nil text) nil target nil 'silent))
    (let ((used last-coding-system-used))
      (list (romacs-lossy-write-tests--bytes (file-local-name target)) used))))

(ert-deftest romacs-lossy-write-keeps-what-a-coding-can-hold ()
  "Line ends, raw bytes and a byte order mark, from a string and from a buffer."
  (let ((octets "\300\240\301\277\316\261\n"))
    (romacs-lossy-write-tests--with-file
     (pcase-dolist (`(,coding ,text ,bytes)
                    `((iso-latin-1-dos "é\n" "\351\r\n") (iso-latin-1-unix ,(string-to-multibyte "é\377") "\351\377")
                      (iso-latin-1-unix "\377" "\377") (no-conversion "\377\r\n" "\377\r\n")
                      (utf-8-unix "α\n" "\316\261\n") (utf-8-with-signature-unix "α" "\357\273\277\316\261")
                      ;; Bytes that look like the inner form of a raw byte are still bytes.
                      (no-conversion ,octets ,octets) (utf-8-unix ,octets ,octets)
                      (utf-8-dos ,octets "\300\240\301\277\316\261\r\n")
                      (utf-8-with-signature-unix ,octets ,(concat "\357\273\277" octets))
                      ;; A unibyte ASCII text is converted as any other is.
                      (iso-latin-1-dos "a\n" "a\r\n") (utf-8-with-signature-dos "a\n" "\357\273\277a\r\n")
                      (utf-16le-unix "a\n" "a\0\n\0")))
       (dolist (host romacs-lossy-write-tests--hosts)
         (dolist (forced '(t nil))
           (dolist (from-buffer '(t nil))
             (ert-info ((format "%s %s forced=%s buffer=%s %S" host coding forced from-buffer text))
               (should (equal (romacs-lossy-write-tests--written text coding forced from-buffer (concat host file))
                              (list bytes coding))))))))))
  (should (equal (encode-coding-string "α" 'iso-latin-1-unix) " "))
  (should (equal (encode-coding-string "α" 'us-ascii-unix) "?")))

(ert-deftest romacs-lossy-write-refuses-what-it-cannot-convert ()
  "A raw byte in UTF-16, and a system whose own Lisp or table must run first."
  (romacs-lossy-write-tests--with-file
   (pcase-dolist (`(,coding ,text) '((utf-16le-unix "\377") (compound-text-with-extensions-unix "a") (eucjp-ms-unix "a")))
     (dolist (host romacs-lossy-write-tests--hosts)
       (dolist (forced '(t nil))
         (dolist (from-buffer '(t nil))
           (ert-info ((format "%s %s forced=%s buffer=%s" host coding forced from-buffer))
             (should (romacs-lossy-write-tests--refusal
                      (lambda () (romacs-lossy-write-tests--written text coding forced from-buffer (concat host file)))))
             (should (equal (romacs-lossy-write-tests--bytes file) "old")))))))))

(ert-deftest romacs-lossy-write-failed-save-stays-dirty-and-locked ()
  "A save in the file's own Latin-1 fails, then one in UTF-8 succeeds."
  (dolist (host romacs-lossy-write-tests--hosts)
    (romacs-lossy-write-tests--with-file
     (let ((coding-system-for-write 'no-conversion)) (write-region "caf\351\n" nil file nil 'silent))
     (let ((select-safe-coding-system-function 'romacs-lossy-write-tests--select)
           (create-lockfiles t) (auto-save-list-file-name nil) (auto-save-hook nil)
           (buffer (let ((coding-system-for-read 'iso-latin-1)) (find-file-noselect (concat host file)))))
       (unwind-protect
           (with-current-buffer buffer
             (should (eq (coding-system-base buffer-file-coding-system) 'iso-latin-1))
             (goto-char (point-max))
             (insert "α\n")
             (ert-info (host)
               (should (romacs-lossy-write-tests--refusal #'save-buffer))
               (should (equal (romacs-lossy-write-tests--bytes file) "caf\351\n"))
               (should (buffer-modified-p))
               (should (equal (buffer-string) "café\nα\n"))
               (when (equal host "") (should (eq (file-locked-p file) t)))
               ;; The recovery file has its own coding system, so it can hold the text.
               (setq buffer-auto-save-file-name (concat file "-recovery"))
               (do-auto-save t t)
               (should (equal (romacs-lossy-write-tests--bytes (concat file "-recovery"))
                              (encode-coding-string "café\nα\n" 'utf-8-unix)))
               (set-buffer-file-coding-system 'utf-8-unix)
               (save-buffer)
               (should-not (buffer-modified-p))
               (should-not (file-locked-p file))
               (should (equal (romacs-lossy-write-tests--bytes file)
                              (encode-coding-string "café\nα\n" 'utf-8-unix)))))
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer))))))

(ert-deftest romacs-lossy-write-checks-the-text-after-the-lock ()
  "Text swapped for other of the same length once the choice was made."
  (romacs-lossy-write-tests--with-file
   (let ((select-safe-coding-system-function 'romacs-lossy-write-tests--select) (calls nil))
     (cl-letf (((symbol-function 'lock-file)
                (lambda (name) (push (cons 'lock name) calls) (erase-buffer) (insert "α")))
               ((symbol-function 'unlock-file) (lambda (name) (push (cons 'unlock name) calls))))
       (with-temp-buffer
         (insert "é")
         (setq buffer-file-coding-system 'iso-latin-1-unix)
         (should (romacs-lossy-write-tests--refusal
                  (lambda () (write-region 1 2 file nil 'silent)))))
       (should (equal calls `((unlock . ,file) (lock . ,file))))
       (should (equal (romacs-lossy-write-tests--bytes file) "old"))))))

(defun romacs-lossy-write-tests--after (effect text span target)
  "Write SPAN of a Latin-1 buffer of TEXT to TARGET, or return the refusal.
The choice of the coding system runs EFFECT, a function, in that buffer."
  (with-temp-buffer
    (insert text)
    (setq buffer-file-coding-system 'iso-latin-1-unix)
    (let ((select-safe-coding-system-function 'romacs-lossy-write-tests--select)
          (romacs-lossy-write-tests--selected effect)
          (source (current-buffer)))
      (or (romacs-lossy-write-tests--refusal
           (lambda () (write-region (car span) (cadr span) target nil 'silent)))
          (not (should (eq (current-buffer) source)))))))

(ert-deftest romacs-lossy-write-takes-the-text-after-the-choice ()
  "The buffer that was to be written is, with what the choice left in it."
  (romacs-lossy-write-tests--with-file
   (let* ((other (generate-new-buffer " *lossy-other*"))
          (switch (lambda () (set-buffer other)))
          (narrow (lambda () (narrow-to-region 2 3)))
          (add (lambda () (goto-char (point-max)) (insert "è")))
          (swap (lambda () (erase-buffer) (insert "αb"))))
     (unwind-protect
         (progn
           (with-current-buffer other (insert "other"))
           (pcase-dolist (`(,effect ,text ,span ,bytes)
                          `((,switch "éb" (nil nil) "\351b") (,switch "éb" (1 3) "\351b")
                            (,switch "αb" (nil nil) nil) (,switch "αb" (1 3) nil)
                            (,narrow "éb" (nil nil) "\351b") (,narrow "éb" (1 3) "\351b") (,narrow "αb" (nil nil) nil)
                            (,add "éb" (nil nil) "\351b\350") (,swap "éb" (nil nil) nil) (,swap "éb" (1 3) nil)))
             (dolist (host romacs-lossy-write-tests--hosts)
               (write-region "old" nil file nil 'silent)
               (ert-info ((format "%s %S %S" host text span))
                 (should (eq (null bytes)
                             (and (romacs-lossy-write-tests--after effect text span (concat host file)) t)))
                 (should (equal (romacs-lossy-write-tests--bytes file) (or bytes "old")))))))
       (kill-buffer other)))))

(ert-deftest romacs-lossy-write-keeps-its-buffer-across-the-lock ()
  "A lock hook that leaves another buffer current does not get that one written."
  (romacs-lossy-write-tests--with-file
   (let ((other (generate-new-buffer " *lossy-other*")))
     (unwind-protect
         (cl-letf (((symbol-function 'lock-file) (lambda (_) (set-buffer other)))
                   ((symbol-function 'unlock-file) #'ignore))
           (with-current-buffer other (insert "other"))
           (should-not (romacs-lossy-write-tests--after nil "éb" '(nil nil) file))
           (should (equal (romacs-lossy-write-tests--bytes file) "\351b")))
       (kill-buffer other)))))

(ert-deftest romacs-lossy-write-gives-back-only-its-own-lock ()
  "A failed write leaves a lock that guards edits, and no lock of its own."
  (romacs-lossy-write-tests--with-file
   (let* ((create-lockfiles t) (link (expand-file-name "link" dir))
          (process-environment (cons (concat "HOME=" dir) process-environment))
          (fail (lambda (start name &optional visit)
                  (should (let ((coding-system-for-write 'us-ascii-unix))
                            (romacs-lossy-write-tests--refusal
                             (lambda () (write-region start nil name nil (or visit 'silent) (and (not visit) name)))))))))
     (funcall fail "α" file)
     (should-not (file-locked-p file))
     (make-symbolic-link file link)
     (let ((buffer (find-file-noselect file)))
       (unwind-protect
           (with-current-buffer buffer
             (insert "α")
             (should (eq (file-locked-p file) t))
             (dolist (name (list file "~/f"))
               (funcall fail "α" name)
               (funcall fail nil name)
               (with-temp-buffer (funcall fail "α" name))
               (let ((create-lockfiles nil)) (funcall fail "α" name))
               (ert-info (name) (should (eq (file-locked-p file) t))))
             (funcall fail nil link t)
             (should (equal (list (file-locked-p file) (file-locked-p link)) '(t nil)))
             (should (buffer-modified-p)))
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer))))))

(ert-deftest romacs-lossy-write-keeps-a-region-no-process-got ()
  "`call-process-region' deletes its region only once the program has the text."
  (with-temp-buffer
    (insert "aα")
    (let* ((coding-system-for-write 'iso-latin-1-unix)
           (message (romacs-lossy-write-tests--refusal (lambda () (call-process-region 1 3 "cat" t nil)))))
      (should (string-search "U+03B1" message))
      ;; This buffer's own coding system had no part in it.
      (should-not (string-search "buffer-file-coding-system" message)))
    (should (equal (buffer-string) "aα"))))

(ert-deftest romacs-lossy-write-remote-multi-batch-and-last-coding ()
  "Remote writes over 64 KiB keep raw boundary bytes and `last-coding-system-used'."
  (romacs-lossy-write-tests--with-file
   (let* ((half (make-string 65535 ?a))
          (raw (string-to-multibyte "\377"))
          (target (concat "/mock:h:" file))
          (orig-message (symbol-function 'message))
          messaged)
     (with-temp-buffer
       (insert half raw half "\n")
       (let ((coding-system-for-write 'utf-8-dos))
         (cl-letf (((symbol-function 'message)
                    (lambda (&rest args)
                      (setq messaged t)
                      (encode-coding-string "é" 'iso-latin-1-unix)
                      (apply orig-message args))))
           (write-region nil nil target nil nil)))
       (should messaged)
       (should (eq last-coding-system-used 'utf-8-dos)))
     (let ((written (romacs-lossy-write-tests--bytes file)))
       (should (= (length written) (+ 65535 1 65535 2)))
       (should (= (aref written 65535) #xff))
       (should (equal (substring written (- (length written) 2)) "\r\n"))))))

(ert-deftest romacs-lossy-write-proceed-lock-keeps-other-owner ()
  "Proceeding without stealing another lock returns not-taken and leaves it alone."
  (romacs-lossy-write-tests--with-file
   (let* ((create-lockfiles t)
          (lock-path (expand-file-name ".#f" dir)))
     (make-symbolic-link "other@otherhost.99999" lock-path)
     (cl-letf (((symbol-function 'ask-user-about-lock) (lambda (&rest _) nil)))
       (should (eq (lock-file file) 'romacs--lock-not-taken))
       (should (let ((coding-system-for-write 'us-ascii-unix))
                 (romacs-lossy-write-tests--refusal
                  (lambda () (write-region "α" nil file nil 'silent file)))))
       (should (equal (file-symlink-p lock-path) "other@otherhost.99999"))))))

(ert-deftest romacs-lossy-write-accepts-markers-and-reversed-bounds ()
  "Local, remote and encrypted region writes accept markers and reversed bounds."
  (require 'epa-file)
  (romacs-lossy-write-tests--with-file
   (let ((enc-file (concat file ".gpg"))
         captured)
     (cl-letf (((symbol-function 'epg-find-configuration) (lambda (_) '((program . "unused"))))
               ((symbol-function 'epg-encrypt-string)
                (lambda (_ text &rest _) (setq captured text) "encrypted")))
       (dolist (target (list file (concat "/mock:h:" file) enc-file))
         (dolist (kind '(markers reversed-markers reversed))
           (setq captured nil)
           (with-temp-buffer
             (setq-local epa-file-encrypt-to nil)
             (insert "0éβ34")
             (let ((coding-system-for-write 'utf-8-unix)
                   (start (pcase kind
                            ('markers (copy-marker 2))
                            ('reversed-markers (copy-marker 5))
                            ('reversed 5)))
                   (end (pcase kind
                          ('markers (copy-marker 5))
                          ('reversed-markers (copy-marker 2))
                          ('reversed 2))))
               (when (equal target file)
                 (should (equal (romacs--write-region-bytes start end target nil 'silent)
                                "\303\251\316\2623")))
               (write-region start end target nil 'silent)))
           (ert-info ((format "%s %s" target kind))
             (should (equal (if (equal target enc-file)
                                captured
                              (romacs-lossy-write-tests--bytes file))
                            "\303\251\316\2623")))))))))

;;; romacs-lossy-write-tests.el ends here
