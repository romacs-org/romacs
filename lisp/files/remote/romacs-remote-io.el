;;; romacs-remote-io.el --- Streaming remote file I/O and Dired listings -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Zero-temp-file `insert-file-contents' and `write-region', `insert-directory'
;; through ls-lisp, remote-side copy/rename, and `file-local-copy'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function romacs--write-region-bytes "write_bytes.rs" (start end filename &optional append visit lockname))
(declare-function romacs--remote-read-file "remote.rs" (filename &optional offset max-bytes))
(declare-function romacs--insert-file-bytes "insert_file.rs" (bytes filename visit beg end replace))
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

(defun romacs-remote--visited-attributes (file)
  "Read fresh target attributes for FILE even when its link is cached."
  (romacs--remote-invalidate file)
  (romacs--remote-stat file t))

(defun romacs-remote--set-visited (file mtime)
  "Make the current buffer visit FILE, unmodified since MTIME."
  (setq buffer-file-name file)
  (set-visited-file-modtime mtime)
  (set-buffer-modified-p nil))

(defun romacs-remote--read-bytes (file offset max-bytes visit)
  "Read FILE with `romacs--remote-read-file' for `insert-file-contents'.
OFFSET and MAX-BYTES are for that primitive.  With VISIT, an empty buffer
that visits nothing yet visits a file its host says is missing, before the
error.  Any other keeps its state: it may hold edits."
  (condition-case err
      (romacs--remote-read-file file offset max-bytes)
    (file-error
     (when (and visit (not buffer-file-name) (zerop (buffer-size))
                (not (romacs-remote--visited-attributes file)))
       (romacs-remote--set-visited file -1))
     (signal (car err) (cdr err)))))

(defun romacs-remote--insert-file-contents (filename &optional visit beg end replace)
  "Insert remote FILENAME in the current buffer, without a local copy.
The arguments are those of `insert-file-contents'.  The count returned is 0
after a REPLACE, as `romacs--insert-file-bytes' asks of its callers."
  (barf-if-buffer-read-only)
  (when (and visit (or beg end))
    (error "Attempt to visit less than an entire file"))
  (let* ((expanded (expand-file-name filename))
         (offset (or beg 0))
         (read (romacs-remote--read-bytes expanded offset (and end (max 0 (- end offset))) visit))
         (inserted (romacs--insert-file-bytes (car read) expanded visit nil nil replace)))
    (when visit (romacs-remote--set-visited expanded (nth 2 read)))
    (list expanded (if replace 0 inserted))))

(defun romacs-remote--encode-region (start end filename append visit lockname)
  "The bytes a write of START..END (or string START) puts in FILENAME.
They are what `write-region' would put in a local file, and it signals what
that would signal.  APPEND, VISIT and LOCKNAME help choose the coding system."
  (save-restriction
    (unless start (widen))
    (romacs--write-region-bytes start end filename append visit lockname)))

(defun romacs-remote--write-region (start end filename &optional append visit lockname mustbenew)
  "Stream buffer region START..END directly to remote FILENAME.
A new file gets the modes of a `default-file-modes' that is its owner's alone.
The umask of the host, set when the connection began, makes any other.
A file that appears between the look for it and the write gets those modes."
  (let* ((modes (default-file-modes)) ; first: another turn may change them in a wait
         (private (zerop (logand modes #o077)))
         (expanded (expand-file-name filename))
         (existing (and (or mustbenew private) (romacs-remote--visited-attributes expanded)))
         (offset (and (integerp append) append))
         (append-flag (and append (not (integerp append)))))
    (when (and mustbenew existing
               (or (eq mustbenew 'excl)
                   (not (y-or-n-p (romacs-icons-question 'delete (format "File %s exists; overwrite? " expanded))))))
      (signal 'file-already-exists (list "File exists" expanded)))
    (let* ((bytes (romacs-remote--encode-region start end expanded append visit lockname))
           (used last-coding-system-used)
           (res (romacs--remote-write-file expanded bytes offset append-flag (and (not append) (null offset))
                                           (and private (not existing) (logand modes #o666))))
           (attr (cdr res)))
      ;; The caller publishes the visited name and clean flag.  This
      ;; write may only have produced a temporary file for a rename.
      (when (and attr (or (eq visit t) (stringp visit)))
        (set-visited-file-modtime (file-attribute-modification-time attr)))
      (unless (or (eq visit 'silent) (and (not (eq visit t)) (not (null visit))))
        (message "Wrote %s" expanded))
      (setq last-coding-system-used used)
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
  "Copy remote FILENAME verbatim to a local temporary file.
Return its path.  The caller is responsible for deleting it."
  (let* ((expanded (expand-file-name filename))
         (ext (file-name-extension expanded t))
         (bytes (car (romacs--remote-read-file expanded)))
         tmp ok)
    (unwind-protect
        (progn
          (setq tmp (make-temp-file "romacs-remote-" nil ext))
          (let ((coding-system-for-write 'no-conversion))
            (write-region bytes nil tmp nil 'silent))
          (setq ok t)
          tmp)
      (when (and tmp (not ok))
        (ignore-errors (delete-file tmp))))))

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
