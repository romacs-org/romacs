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

(ert-deftest romacs-lossy-write-is-refused-by-every-encoder ()
  "Each kind of coding system writes what it has and refuses the rest."
  (romacs-lossy-write-tests--with-file
   ;; A raw byte is no character that UTF-16 has, but the others keep it.
   (pcase-dolist (`(,coding ,held ,lacking)
                  '((iso-latin-1-unix "é\377" "😀") (koi8-r-unix "я\377" "😀") (euc-jp-unix "α\377" "😀")
                    (iso-2022-jp-unix "α" "😀") (iso-safe-unix "a" "α") (emacs-mule-unix "α\377" "😀")
                    (shift_jis-unix "α\377" "😀") (big5-unix "α\377" "😀") (utf-16le-unix "α😀" "\377")))
     (let ((coding-system-for-write coding)
           (held (string-to-multibyte held)) (lacking (string-to-multibyte lacking)))
       (ert-info ((symbol-name coding))
         (write-region held nil file nil 'silent)
         (should (equal (romacs-lossy-write-tests--bytes file) (encode-coding-string held coding)))
         (should (romacs-lossy-write-tests--refusal
                  (lambda () (write-region (concat held lacking) nil file nil 'silent))))
         (should (equal (romacs-lossy-write-tests--bytes file) (encode-coding-string held coding))))))))

(ert-deftest romacs-lossy-write-keeps-what-a-coding-can-hold ()
  "Line ends, raw bytes and a byte order mark go out as before, and a string
that is encoded for another use still gets the substitutes."
  (romacs-lossy-write-tests--with-file
   (dolist (host romacs-lossy-write-tests--hosts)
     (pcase-dolist (`(,coding ,text ,bytes)
                    `((iso-latin-1-dos "é\n" "\351\r\n") (iso-latin-1-unix ,(string-to-multibyte "é\377") "\351\377")
                      (iso-latin-1-unix "\377" "\377") (no-conversion "\377\r\n" "\377\r\n")
                      (utf-8-unix "α\n" "\316\261\n") (utf-8-with-signature-unix "α" "\357\273\277\316\261")))
       (let ((coding-system-for-write coding))
         (write-region text nil (concat host file) nil 'silent)
         (should (equal (list host coding (romacs-lossy-write-tests--bytes file)) (list host coding bytes)))))))
  (should (equal (encode-coding-string "α" 'iso-latin-1-unix) " "))
  (should (equal (encode-coding-string "α" 'us-ascii-unix) "?")))

(ert-deftest romacs-lossy-write-failed-save-stays-dirty-and-locked ()
  "A save in the file's own Latin-1 fails, then one in UTF-8 succeeds."
  (dolist (host romacs-lossy-write-tests--hosts)
    (romacs-lossy-write-tests--with-file
     (let ((coding-system-for-write 'no-conversion)) (write-region "caf\351\n" nil file nil 'silent))
     (let ((select-safe-coding-system-function 'romacs-lossy-write-tests--select)
           (create-lockfiles t) (auto-save-list-file-name nil) (auto-save-hook nil)
           (buffer (find-file-noselect (concat host file))))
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

(ert-deftest romacs-lossy-write-remote-takes-the-text-after-the-choice ()
  "What the choice of a coding system left in the buffer is what goes out."
  (romacs-lossy-write-tests--with-file
   (let ((select-safe-coding-system-function 'romacs-lossy-write-tests--select))
     (pcase-dolist (`(,text ,bytes) '(("α" "old") ("è" "\350")))
       (with-temp-buffer
         (insert "é")
         (setq buffer-file-coding-system 'iso-latin-1-unix)
         (let ((romacs-lossy-write-tests--selected (lambda () (erase-buffer) (insert text))))
           (should (eq (equal text "α")
                       (and (romacs-lossy-write-tests--refusal
                             (lambda () (write-region 1 2 (concat "/mock:h:" file) nil 'silent)))
                            t)))))
       (should (equal (romacs-lossy-write-tests--bytes file) bytes))))))

;;; romacs-lossy-write-tests.el ends here
