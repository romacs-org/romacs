;;; romacs-remote-io.el --- Streaming remote file I/O and Dired listings -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Zero-temp-file `insert-file-contents' and `write-region', `insert-directory'
;; through ls-lisp, remote-side copy/rename, and `file-local-copy'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function romacs--remote-read-file "remote.rs" (filename &optional offset max-bytes))
(declare-function romacs--remote-read-file-text "remote.rs" (filename &optional offset max-bytes try-utf8))
(declare-function romacs--remote-write-file "remote.rs" (filename bytes &optional offset append atomic mode))
(declare-function romacs--remote-read-dir "remote.rs" (filename &optional with-attrs id-format))
(declare-function romacs--remote-stat "remote.rs" (filename &optional follow id-format))
(declare-function romacs--remote-read-link "remote.rs" (filename))
(declare-function romacs--remote-copy "remote.rs" (from to &optional replace preserve-time))
(declare-function romacs--remote-rename "remote.rs" (from to &optional replace))
(declare-function romacs--remote-hard-link "remote.rs" (target linkname &optional replace))
(declare-function romacs--remote-symlink "remote.rs" (target linkname &optional replace))
(declare-function romacs--remote-mkdir "remote.rs" (filename &optional parents mode))
(declare-function romacs--remote-delete "remote.rs" (filename &optional recursive is-dir))
(declare-function romacs--remote-file-p "remote.rs" (filename))
(declare-function romacs--remote-parse "remote.rs" (filename))
(declare-function romacs--remote-invalidate "remote.rs" (filename))
(declare-function ls-lisp--insert-directory "ls-lisp" (file switches wildcard full-directory-p))

(defun romacs-remote--auto-coding (filename contents)
  "The coding system FILENAME or its CONTENTS name, nil when neither does.
CONTENTS are bytes, or text that was UTF-8."
  (when set-auto-coding-function
    ;; It wants the first 1k and the last 3k of the bytes.
    (let* ((size (length contents))
           (sample (if (<= size 4096) contents
                     (concat (substring contents 0 1024) (substring contents (- size 3072))))))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert (if (multibyte-string-p sample) (encode-coding-string sample 'utf-8-unix) sample))
        (goto-char (point-min))
        (save-excursion (funcall set-auto-coding-function filename (buffer-size)))))))

(defun romacs-remote--decode (contents utf-8 coding)
  "CONTENTS as text, and the coding system they were in, as a cons.
CONTENTS are bytes, or with UTF-8 the text of UTF-8 ones, which is right
as it is unless CODING, the coding system asked for or nil, or a byte
that takes part in detection says otherwise."
  (let ((system (or coding 'undecided)))
    (if (and utf-8
             (or (eq system 'utf-8-unix)
                 (and (memq system '(undecided prefer-utf-8 utf-8))
                      (not (string-search "\r" contents))
                      (not (string-search "\0" contents))
                      (or (eq system 'utf-8)
                          (/= (length contents) (string-bytes contents))
                          (not (string-search "\e" contents))))))
        (cons contents 'utf-8-unix)
      (let ((bytes (if (multibyte-string-p contents)
                       (encode-coding-string contents 'utf-8-unix)
                     contents)))
        (cond
         ((or (eq system 'no-conversion) (not enable-multibyte-characters))
          (cons bytes coding))
         ((eq (coding-system-type system) 'undecided)
          (let ((text (let ((inhibit-iso-escape-detection t))
                        (decode-coding-string bytes system))))
            ;; The ASCII copy path skips both NUL and LF detection.
            (cons text
                  (if (and (eq last-coding-system-used 'undecided) (string-search "\e" bytes))
                      (cond ((and (not inhibit-null-byte-detection) (string-search "\0" bytes)) 'no-conversion)
                            ((and (not inhibit-eol-conversion) (string-search "\n" bytes)) 'undecided-unix)
                            (t system))
                    last-coding-system-used))))
         (t (cons (decode-coding-string bytes system) last-coding-system-used)))))))

(defun romacs-remote--visited-attributes (file)
  "Read fresh target attributes for FILE even when its link is cached."
  (romacs--remote-invalidate file)
  (romacs--remote-stat file t))

(defun romacs-remote--set-visited (file mtime)
  "Make the current buffer visit FILE, unmodified since MTIME."
  (setq buffer-file-name file)
  (set-visited-file-modtime mtime)
  (set-buffer-modified-p nil))

(defun romacs-remote--read-text (file offset max-bytes want-utf8 visit)
  "Read FILE with `romacs--remote-read-file-text' for `insert-file-contents'.
OFFSET, MAX-BYTES and WANT-UTF8 are for that primitive.  With VISIT, an
empty buffer that visits nothing yet visits a file its host says is
missing, before the error.  Any other keeps its state: it may hold edits."
  (condition-case err
      (romacs--remote-read-file-text file offset max-bytes want-utf8)
    (file-error
     (when (and visit (not buffer-file-name) (zerop (buffer-size))
                (not (romacs-remote--visited-attributes file)))
       (romacs-remote--set-visited file -1))
     (signal (car err) (cdr err)))))

(defun romacs-remote--common-tail (old new head)
  "How many characters OLD and NEW end with alike, past their first HEAD.
Halving what is left to compare reads each character about once."
  (let ((low 0) (high (- (min (length old) (length new)) head)))
    (while (< low high)
      (let ((middle (- high (/ (- high low) 2))))
        (if (eq t (compare-strings old (- (length old) middle) (- (length old) low)
                                   new (- (length new) middle) (- (length new) low)))
            (setq low middle)
          (setq high (1- middle)))))
    low))

(defun romacs-remote--replace-text (text)
  "Make TEXT the accessible text, as `insert-file-contents' does with REPLACE.
Only what lies between their common head and tail changes, so markers and
overlays elsewhere stay.  That is linear, where a full comparison is not.
Point inside the change keeps its relative place."
  (let* ((old (buffer-substring-no-properties (point-min) (point-max)))
         (same (compare-strings old nil nil text nil nil)))
    (unless (eq same t)
      (let* ((head (1- (abs same)))
             (tail (romacs-remote--common-tail old text head))
             (from (+ (point-min) head))
             (to (- (point-max) tail))
             (new (substring text head (- (length text) tail)))
             (inside (and (< from (point)) (<= (point) to)
                          (/ (* (- (point) from) (length new)) (- to from)))))
        (replace-region-contents from to new 0)
        (when inside (goto-char (+ from inside)))))))

(defun romacs-remote--insert-file-contents (filename &optional visit beg end replace)
  "Stream remote FILENAME directly into the current buffer without temp files."
  (barf-if-buffer-read-only)
  (let* ((expanded (expand-file-name filename))
         (offset (or beg 0))
         (max-bytes (and end (- end offset)))
         (want-utf8 (and enable-multibyte-characters
                         (memq coding-system-for-read '(nil utf-8 utf-8-unix undecided))))
         (res (romacs-remote--read-text expanded offset max-bytes want-utf8 visit))
         (raw (nth 0 res))
         (mtime (nth 2 res))
         (named (or coding-system-for-read (romacs-remote--auto-coding expanded raw)
                    (car (find-operation-coding-system 'insert-file-contents expanded))))
         (_ (when (and visit named (zerop (buffer-size)) (coding-system-get named :for-unibyte))
              (set-buffer-multibyte nil)))
         (decoded-pair (romacs-remote--decode raw (nth 3 res) named))
         (text (car decoded-pair))
         (coding (cdr decoded-pair))
         (inserted 0))
    (if replace
        (progn
          (romacs-remote--replace-text text)
          (setq inserted (length text)))
      (let ((start (point)))
        (insert text)
        (setq inserted (- (point) start))
        (goto-char start)))
    (setq last-coding-system-used coding)
    (when visit
      (romacs-remote--set-visited expanded mtime)
      (unless (zerop inserted) (after-insert-file-set-coding inserted visit)))
    (list expanded inserted)))

(defun romacs-remote--safe-coding (start end filename)
  "A coding system that can encode START to END for FILENAME, asking if need be."
  (let ((coding (or (and (local-variable-p 'buffer-file-coding-system) buffer-file-coding-system)
                    (cdr (find-operation-coding-system 'write-region start end filename))
                    buffer-file-coding-system
                    'utf-8-unix)))
    (if (not (fboundp select-safe-coding-system-function)) coding
      (funcall select-safe-coding-system-function
               (or start (point-min)) (if start end (point-max)) coding nil filename))))

(defun romacs-remote--encode-region (start end filename)
  "Encode region START..END (or string START) for remote FILENAME."
  (let* ((raw (cond ((stringp start) start)
                    ((null start) (buffer-substring-no-properties (point-min) (point-max)))
                    (t (buffer-substring-no-properties start end))))
         (coding (or coding-system-for-write
                     (romacs-remote--safe-coding start end filename))))
    (prog1 (if (or (multibyte-string-p raw) (and (not (stringp start)) enable-multibyte-characters))
               (encode-coding-string raw coding)
             raw)
      (setq last-coding-system-used coding))))

(defun romacs-remote--write-region (start end filename &optional append visit _lockname mustbenew)
  "Stream buffer region START..END directly to remote FILENAME."
  (let* ((expanded (expand-file-name filename))
         (offset (and (integerp append) append))
         (append-flag (and append (not (integerp append)))))
    (when (and mustbenew (romacs-remote--visited-attributes expanded)
               (or (eq mustbenew 'excl)
                   (not (y-or-n-p (romacs-icons-question 'delete (format "File %s exists; overwrite? " expanded))))))
      (signal 'file-already-exists (list "File exists" expanded)))
    (let* ((bytes (romacs-remote--encode-region start end expanded))
           (res (romacs--remote-write-file expanded bytes offset append-flag (and (not append) (null offset))))
           (attr (cdr res)))
      ;; The caller publishes the visited name and clean flag.  This
      ;; write may only have produced a temporary file for a rename.
      (when (and attr (or (eq visit t) (stringp visit)))
        (set-visited-file-modtime (file-attribute-modification-time attr)))
      (unless (or (eq visit 'silent) (and (not (eq visit t)) (not (null visit))))
        (message "Wrote %s" expanded))
      nil)))

(defun romacs-remote--insert-directory (filename switches &optional wildcard full-directory-p)
  "Handle `insert-directory' with ls-lisp, over one read of the directory.
SWITCHES is a string or a list of strings, as `insert-directory' takes it.
A single file that is gone lists as nothing, for a list of files to go on
past it as `ls' does; its name is a pattern only with WILDCARD."
  (require 'ls-lisp)
  (condition-case err
      (let ((ls-lisp-support-shell-wildcards (and wildcard ls-lisp-support-shell-wildcards)))
        (ls-lisp--insert-directory filename (if (listp switches) (string-join switches " ") switches)
                                   wildcard full-directory-p))
    (file-error
     (when (or wildcard full-directory-p (file-exists-p filename))
       (signal (car err) (cdr err))))))

(defun romacs-remote--same-host-p (a b)
  "Return non-nil when A and B reside on the same remote connection.
Methods such as `ssh' and `scp' are names of one."
  (let ((ka (nth 6 (romacs--remote-parse a)))
        (kb (nth 6 (romacs--remote-parse b))))
    (and ka kb (equal ka kb))))

(defun romacs-remote--file-equal-p (file1 file2)
  "Handle `file-equal-p' for FILE1 and FILE2, following links."
  (let ((e1 (expand-file-name file1))
        (e2 (expand-file-name file2)))
    (and (romacs-remote--same-host-p e1 e2)
         (let ((a1 (romacs--remote-stat e1 t))
               (a2 (romacs--remote-stat e2 t)))
           (and a1 a2
                (equal (file-attribute-inode-number a1) (file-attribute-inode-number a2))
                (equal (file-attribute-device-number a1) (file-attribute-device-number a2)))))))

(defun romacs-remote--replace-p (to ok)
  "Return non-nil if OK permits replacing TO, or signal on refusal.
An integer asks only if TO already exists."
  (cond ((and ok (not (integerp ok))) t)
        ((not (or (file-exists-p to) (file-symlink-p to))) nil)
        ((and (integerp ok)
              (yes-or-no-p (romacs-icons-question 'delete (format "File %s already exists; overwrite anyway? " to)))) t)
        (t (signal 'file-already-exists (list "File already exists" to)))))

(defun romacs-remote--put (put from to replace loses-p)
  "Call PUT to put FROM at TO on their host, with t to replace what is there.
It is called with nil first, so that a new TO costs one request.  If TO
exists and REPLACE is non-nil, LOSES-P says of FROM and TO, asked of the
host afresh, whether to refuse.  Agents, older ones above all, may empty
or delete a file that is put onto itself."
  (condition-case err
      (funcall put nil)
    (file-already-exists
     (unless replace (signal (car err) (cdr err)))
     (mapc #'romacs--remote-invalidate (list from to))
     (when (funcall loses-p from to)
       (signal 'file-error (list "Input and output files are the same" from to)))
     (funcall put t))))

(defun romacs-remote--last-name-p (from to)
  "Return non-nil if TO is the only name of the file that FROM leads to.
This asks the host itself: a handler may not know a name the client reads."
  (let ((attr (romacs--remote-stat to)))
    (and attr (not (stringp (file-attribute-type attr)))
         (= (file-attribute-link-number attr) 1)
         (romacs-remote--file-equal-p from to))))

(defun romacs-remote--copy-bytes (from)
  "Read FROM as bytes for a copy between hosts."
  ;; Reading a pipe would wait for ever.
  (unless (file-regular-p from)
    (signal 'file-error (list "Non-regular file" from)))
  (if (romacs--remote-file-p from)
      (car (romacs--remote-read-file from))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally from)
      (buffer-string))))

(defun romacs-remote--copy-between (from to replace keep-time keep-modes)
  "Copy the file FROM to TO on another host, as `copy-file' does on one.
A new TO is its owner's alone until it is whole and gets FROM's modes."
  ;; What is known of TO may be some seconds old.
  (when (and (not replace) (romacs--remote-file-p to))
    (romacs--remote-invalidate to)
    (romacs-remote--replace-p to nil))
  (let* ((bytes (romacs-remote--copy-bytes from))
         (coding-system-for-write 'no-conversion)
         (new (not (file-exists-p to)))
         (modes (file-modes from)))
    (if (and new (romacs--remote-file-p to))
        (romacs--remote-write-file to bytes nil nil t #o600)
      (with-file-modes #o600
        (write-region bytes nil to nil 'silent nil (unless replace 'excl))))
    (cond (keep-modes (set-file-modes to modes))
          (new (set-file-modes to (logand modes #o777 (default-file-modes)))))
    (when keep-time
      (set-file-times to (file-attribute-modification-time (file-attributes (file-truename from)))))))

(defun romacs-remote--copy-file
    (file newname &optional ok-if-already-exists keep-time _preserve-uid-gid preserve-permissions)
  "Copy FILE to NEWNAME, staying remote-side when both share a host."
  (let ((from (expand-file-name file))
        (to (expand-file-name newname)))
    (when (and (file-directory-p to) (not (file-directory-p from)))
      ;; Not `expand-file-name', here or below: a file may be named "~".
      (setq to (concat (file-name-as-directory to) (file-name-nondirectory from))))
    (let ((replace (romacs-remote--replace-p to ok-if-already-exists)))
      (if (romacs-remote--same-host-p from to)
          (romacs-remote--put (lambda (replace) (romacs--remote-copy from to replace keep-time))
                              from to replace #'romacs-remote--file-equal-p)
        (romacs-remote--copy-between from to replace keep-time preserve-permissions)))))

(defun romacs-remote--copy-directory (directory newname &optional keep-time parents copy-contents)
  "Recursively copy DIRECTORY to NEWNAME across local or remote hosts.
As with `copy-directory', NEWNAME becomes the copy, unless it is a
directory name and COPY-CONTENTS is nil, when the copy goes inside it."
  (let* ((src (file-name-as-directory (expand-file-name directory)))
         (to (expand-file-name newname))
         (dst (if (or copy-contents (not (directory-name-p to)))
                  (directory-file-name to)
                (concat to (file-name-nondirectory (directory-file-name src))))))
    (let ((new (not (file-directory-p dst))))
      (when (or new (not (directory-name-p to))) (make-directory dst parents))
      (when new (set-file-modes dst #o700))
      ;; A move deletes all that is there, so what is listed must be too.
      (when (romacs--remote-file-p src) (romacs--remote-invalidate src))
      (dolist (entry (directory-files src t directory-files-no-dot-files-regexp))
        (let ((target (concat (file-name-as-directory dst) (file-name-nondirectory entry)))
              (type (file-attribute-type (file-attributes entry))))
          (cond ((stringp type) (make-symbolic-link type target t))
                (type (romacs-remote--copy-directory entry (file-name-as-directory target) keep-time parents t))
                (t (copy-file entry target t keep-time)))))
      ;; Last: a directory one may not write to could not be filled.
      (when new (set-file-modes dst (file-modes src)))
      (when keep-time
        (set-file-times dst (file-attribute-modification-time (file-attributes src)))))))

(defun romacs-remote--move-between (from to ok-if-already-exists)
  "Move FROM to TO on another host or file system.
Copy it, then delete it once the copy is whole."
  (let ((type (file-attribute-type (file-attributes from))))
    (cond ((stringp type) (make-symbolic-link type to ok-if-already-exists))
          ((not type) (romacs-remote--copy-file from to ok-if-already-exists t nil t))
          ((file-exists-p to) (signal 'file-already-exists (list "File already exists" to)))
          (t (copy-directory from to t)))
    (if (eq type t) (delete-directory from t) (delete-file from))))

(defun romacs-remote--rename-file (file newname &optional ok-if-already-exists)
  "Rename FILE to NEWNAME, staying remote-side when both share a host.
A link does not replace the last name of the file it leads to.
FILE goes into NEWNAME when that is a directory name."
  (let* ((from (expand-file-name file))
         (to (expand-file-name (if (directory-name-p newname)
                                   (concat newname (file-name-nondirectory (directory-file-name from)))
                                 newname))))
    (if (romacs-remote--same-host-p from to)
        (let ((replace (romacs-remote--replace-p to ok-if-already-exists)))
          (condition-case err
              (romacs-remote--put (lambda (replace) (romacs--remote-rename from to replace))
                                  from to replace
                                  (lambda (from to)
                                    (and (romacs--remote-read-link from) (romacs-remote--last-name-p from to))))
            (file-error
             ;; EXDEV, in either agent's words: another file system of the host.
             (if (string-match-p "\\(?:os error\\|Errno\\) 18\\_>" (format "%s" (nth 2 err)))
                 (romacs-remote--move-between from to replace)
               (signal (car err) (cdr err))))))
      (romacs-remote--move-between from to ok-if-already-exists))))

(defun romacs-remote--add-name-to-file (file newname &optional ok-if-already-exists)
  "Give FILE the additional name NEWNAME on its host."
  (let* ((from (expand-file-name file))
         (to (expand-file-name newname))
         (local (or (nth 4 (romacs--remote-parse from)) from)))
    (romacs-remote--put
     (lambda (replace) (romacs--remote-hard-link local to replace))
     from to (romacs-remote--replace-p to ok-if-already-exists)
     (lambda (from to)
       (or (and (romacs-remote--same-host-p from to)
                (equal local (nth 4 (romacs--remote-parse to))))
           (romacs-remote--last-name-p from to))))))

(defun romacs-remote--make-symbolic-link (target linkname &optional ok-if-already-exists)
  "Make remote LINKNAME a symbolic link to TARGET, stored as it is given."
  (let ((link (expand-file-name linkname)))
    (romacs--remote-symlink target link (romacs-remote--replace-p link ok-if-already-exists))))

(defun romacs-remote--file-local-copy (filename)
  "Stream remote FILENAME to a local temporary file and return its path."
  (let* ((expanded (expand-file-name filename))
         (ext (file-name-extension expanded t))
         (tmp (make-temp-file "romacs-remote-" nil ext))
         (res (romacs--remote-read-file expanded))
         (coding-system-for-write 'no-conversion))
    (write-region (car res) nil tmp nil 'silent)
    tmp))

(defun romacs-remote--load (file &optional noerror nomessage nosuffix must-suffix)
  "Load remote Lisp FILE by streaming it into a temporary local copy."
  (let ((local (condition-case err
                   (romacs-remote--file-local-copy file)
                 (error (if noerror nil (signal (car err) (cdr err)))))))
    (when local
      (unwind-protect
          (load local noerror nomessage nosuffix must-suffix)
        (ignore-errors (delete-file local))))))

(provide 'romacs-remote-io)
;;; romacs-remote-io.el ends here
