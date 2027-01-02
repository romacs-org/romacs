;;; romacs-inherited-archive-tests.el --- Tar headers as GNU reads them  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; `tar-header-block-tokenize' (lisp/files/tar-mode.el) over synthetic
;; archives.  The expected headers were recorded from pinned GNU.

(require 'cl-lib)
(require 'ert)
(require 'tar-mode)

(defconst romacs-inherited-archive-tests--offsets
  '((:name . 0) (:mode . 100) (:uid . 108) (:gid . 116) (:size . 124)
    (:mtime . 136) (:type . 156) (:link . 157) (:magic . 257)
    (:uname . 265) (:gname . 297) (:prefix . 345))
  "The offsets of the header fields the tests write.")

(defconst romacs-inherited-archive-tests--posix (concat "ustar" (string 0) "00")
  "The POSIX magic and version.")

(defconst romacs-inherited-archive-tests--gnu "ustar  "
  "The old GNU magic and version, less the final NUL.")

(defun romacs-inherited-archive-tests--header (&rest fields)
  "A 512-byte header block of FIELDS, keywords and byte strings.
Mode 644, uid 1000, gid 100, size 5 and mtime 1700000000 unless given."
  (let ((block (string-to-unibyte (make-string 512 0))))
    (cl-loop for (key value) on (append (list :mode "0000644" :uid "0001750"
                                              :gid "0000144" :size "00000000005"
                                              :mtime (format "%011o" 1700000000))
                                        fields)
             by #'cddr
             do (let ((at (alist-get key romacs-inherited-archive-tests--offsets)))
                  (dotimes (i (length value))
                    (aset block (+ at i) (aref value i)))))
    block))

(defun romacs-inherited-archive-tests--archive (parts)
  "A tar file of PARTS: header field plists, or data padded to whole blocks."
  (mapconcat (lambda (part)
               (if (stringp part)
                   (concat part (make-string (mod (- (length part)) 512) 0))
                 (apply #'romacs-inherited-archive-tests--header part)))
             parts ""))

(defun romacs-inherited-archive-tests--size (data)
  "The size field of DATA."
  (format "%011o" (length data)))

(defun romacs-inherited-archive-tests--pax (&rest records)
  "Pax extended data of RECORDS, keys and values.
Each record starts with its own length in bytes, that number included."
  (cl-loop for (key value) on records by #'cddr
           concat (let ((body (format " %s=%s\n" key value)))
                    (cl-loop for n from 1
                             when (= n (+ (length body) (length (number-to-string n))))
                             return (format "%d%s" n body)))))

(defun romacs-inherited-archive-tests--observe (parts &optional disable-slash)
  "Tokenize the first block of PARTS from a sentinel point and match data.
Return the header as a list, markers as positions, then point and the
match data's positions."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert (romacs-inherited-archive-tests--archive parts))
    (goto-char (point-min))
    (set-match-data '(0 1))
    (list (mapcar (lambda (slot)
                    (if (markerp slot)
                        (list :marker (marker-position slot)
                              (marker-insertion-type slot))
                      slot))
                  (tar-header-block-tokenize (point-min) 'utf-8-unix
                                             disable-slash))
          (point)
          (seq-filter #'integerp (match-data t)))))

(defun romacs-inherited-archive-tests--tokenize (parts &optional disable-slash)
  "The header of the first block of PARTS as a list, markers as positions."
  (car (romacs-inherited-archive-tests--observe parts disable-slash)))

(ert-deftest romacs-inherited-archive-posix-header-joins-its-prefix ()
  (let ((posix romacs-inherited-archive-tests--posix))
    (should (equal (romacs-inherited-archive-tests--tokenize
                    `((:name "c.txt" :magic ,posix :prefix "a/b"
                       :uname "me" :gname "us")))
                   `(tar-header (:marker 513 nil) "a/b/c.txt" 420 1000 100 5
                                1700000000 0 nil "" ,(substring posix 0 6)
                                "me" "us" 0 0 nil)))
    (should (equal (romacs-inherited-archive-tests--tokenize
                    `((:name "c.txt" :prefix "a/b"
                       :magic ,romacs-inherited-archive-tests--gnu)))
                   '(tar-header (:marker 513 nil) "c.txt" 420 1000 100 5
                                1700000000 0 nil "" "ustar " "" "" 0 0 nil)))))

(ert-deftest romacs-inherited-archive-trailing-slash-makes-a-directory ()
  (should (equal (romacs-inherited-archive-tests--tokenize '((:name "dir/")))
                 '(tar-header (:marker 513 nil) "dir/" 420 1000 100 5
                              1700000000 0 5 "" nil nil nil 0 0 nil)))
  (should (equal (romacs-inherited-archive-tests--tokenize '((:name "dir/")) t)
                 '(tar-header (:marker 513 nil) "dir/" 420 1000 100 5
                              1700000000 0 nil "" nil nil nil 0 0 nil))))

(ert-deftest romacs-inherited-archive-empty-block-ends-short-block-signals ()
  (should-not (romacs-inherited-archive-tests--tokenize (list (make-string 1024 0))))
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert (make-string 300 ?a))
    (should (equal (should-error (tar-header-block-tokenize (point-min) 'utf-8-unix))
                   '(error "Malformed Tar header")))))

(ert-deftest romacs-inherited-archive-gnu-long-names-rename-the-next-entry ()
  (let* ((gnu romacs-inherited-archive-tests--gnu)
         (link (concat (make-string 120 ?k) "/target" (string 0)))
         (name (concat (make-string 130 ?n) "/dir/" (string 0))))
    (should (equal (romacs-inherited-archive-tests--tokenize
                    `((:name "././@LongLink" :magic ,gnu :type "K"
                       :size ,(romacs-inherited-archive-tests--size link))
                      ,link
                      (:name "././@LongLink" :magic ,gnu :type "L"
                       :size ,(romacs-inherited-archive-tests--size name))
                      ,name
                      (:name "truncated/" :magic ,gnu)))
                   `(tar-header (:marker 2561 nil) ,(substring name 0 -1)
                                420 1000 100 5 1700000000 0 5
                                ,(substring link 0 -1) "ustar " "" "" 0 0
                                (:marker 1 t))))
    (should-error (romacs-inherited-archive-tests--tokenize
                   `((:name "././@LongLink" :magic ,gnu :type "L"
                      :size ,(romacs-inherited-archive-tests--size name))
                     ,name ,(make-string 1024 0)))
                  :type 'wrong-type-argument)))

(ert-deftest romacs-inherited-archive-pax-records-override-the-next-entry ()
  (let ((posix romacs-inherited-archive-tests--posix)
        (records (romacs-inherited-archive-tests--pax
                  "path" "pax/long/name" "mtime" "99" "linkpath" "lp"
                  "gname" "grp")))
    (should (equal (romacs-inherited-archive-tests--tokenize
                    `((:name "PaxHeader/x" :magic ,posix :type "x"
                       :size ,(romacs-inherited-archive-tests--size records))
                      ,records
                      (:name "short" :magic ,posix :type "2" :uname "u")))
                   `(tar-header (:marker 1537 nil) "pax/long/name" 420 1000 100
                                5 99 0 2 "lp" ,(substring posix 0 6) "u" "grp"
                                0 0 nil)))))

(ert-deftest romacs-inherited-archive-leaves-point-and-match-data-as-gnu ()
  (let* ((posix romacs-inherited-archive-tests--posix)
         (magic (substring posix 0 6))
         (outer (romacs-inherited-archive-tests--pax "path" "outer" "uid" "1"))
         (inner (romacs-inherited-archive-tests--pax "path" "inner" "gid" "2")))
    (should (equal (romacs-inherited-archive-tests--observe '((:name "dir/")))
                   '((tar-header (:marker 513 nil) "dir/" 420 1000 100 5
                                 1700000000 0 5 "" nil nil nil 0 0 nil)
                     1 (3 4))))
    (should (equal (romacs-inherited-archive-tests--observe
                    `((:name "ln" :magic ,posix :prefix "a/b" :type "2"
                       :link ,(encode-coding-string "café/x" 'utf-8))))
                   `((tar-header (:marker 513 nil) "a/b/ln" 420 1000 100 5
                                 1700000000 0 2 "café/x" ,magic "" "" 0 0 nil)
                     1 (345 349))))
    ;; The outer pax header's records apply last; its uname takes the uid.
    (should (equal (romacs-inherited-archive-tests--observe
                    `((:name "PaxHeader/o" :magic ,posix :type "x"
                       :size ,(romacs-inherited-archive-tests--size outer))
                      ,outer
                      (:name "PaxHeader/i" :magic ,posix :type "x"
                       :size ,(romacs-inherited-archive-tests--size inner))
                      ,inner
                      (:name "short" :magic ,posix)))
                   `((tar-header (:marker 2561 nil) "outer" 420 "1" "2" 5
                                 1700000000 0 nil "" ,magic "1" "" 0 0 nil)
                     2049 (345 346))))))

(ert-deftest romacs-inherited-archive-tar-mode-lists-every-kind-of-entry ()
  (let* ((posix romacs-inherited-archive-tests--posix)
         (gnu romacs-inherited-archive-tests--gnu)
         (empty "00000000000")
         (long (concat (make-string 110 ?l) "/file" (string 0)))
         (records (romacs-inherited-archive-tests--pax "path" "pax/name"))
         (archive (romacs-inherited-archive-tests--archive
                   `((:name "a.txt" :magic ,posix) "hello"
                     (:name "d/" :magic ,posix :size ,empty)
                     (:name "ln" :magic ,posix :type "2" :link "a.txt")
                     (:name "././@LongLink" :magic ,gnu :type "L"
                      :size ,(romacs-inherited-archive-tests--size long))
                     ,long
                     (:name "cut" :magic ,gnu :size ,empty)
                     (:name "PaxHeader/p" :magic ,posix :type "x"
                      :size ,(romacs-inherited-archive-tests--size records))
                     ,records
                     (:name "p" :magic ,posix :size ,empty)
                     ,(make-string 1024 0))))
         (buffer (generate-new-buffer "archive.tar")))
    (unwind-protect
        (with-current-buffer buffer
          (set-buffer-multibyte nil)
          (insert archive)
          (tar-mode)
          (should (equal (mapcar (lambda (header)
                                   (list (tar-header-name header)
                                         (tar-header-link-type header)
                                         (tar-header-size header)))
                                 tar-parse-info)
                         `(("a.txt" nil 5) ("d/" 5 0) ("ln" 2 5)
                           (,(substring long 0 -1) nil 0) ("pax/name" nil 0))))
          (should (= (count-lines (point-min) (point-max)) 5)))
      (kill-buffer buffer))))

(defun romacs-inherited-archive-tests--reject-lossy-edit (parent)
  "Check a failed edit preserves PARENT and its bytes."
  (let* ((owner (buffer-local-value 'tar-data-buffer parent))
         (before (with-current-buffer owner (buffer-string)))
         (buffer-file-coding-system 'iso-latin-1))
    (insert "π")
    (should-error (tar-subfile-save-buffer))
    (should (buffer-modified-p))
    (should-not (buffer-modified-p parent))
    (should (equal before (with-current-buffer owner (buffer-string))))
    (delete-char -1)))

(ert-deftest romacs-inherited-archive-save-growing-member ()
  "Saving across a block boundary must preserve the following member."
  (let* ((file (make-temp-file "members" nil ".tar"))
         (make-backup-files nil)
         parent child)
    (unwind-protect
        (save-window-excursion
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (dolist (name '("a" "b"))
              (insert (tar-header-serialize (tar-new-regular-file-header name 1) t)
                      name (make-string 511 0)))
            (insert (make-string 1024 0))
            (write-region (point-min) (point-max) file nil 'silent))
          (switch-to-buffer (setq parent (find-file-noselect file)))
          (tar-extract)
          (setq child (current-buffer))
          (goto-char (point-max))
          (romacs-inherited-archive-tests--reject-lossy-edit parent)
          (erase-buffer)
          (insert "z")
          (save-buffer)
          (should (buffer-modified-p parent))
          (insert (make-string 512 ?x))
          (save-buffer)
          (should-not (buffer-modified-p))
          (with-current-buffer parent
            (should (buffer-modified-p))
            (should (= (tar-header-data-start (cadr tar-parse-info)) 2049))
            (save-buffer)
            (should-not (buffer-modified-p)))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (should (= 513 (tar-header-size (tar-header-block-tokenize 1 nil))))
            (should (equal (buffer-substring 513 1026) (concat "z" (make-string 512 ?x))))
            (should (equal (buffer-substring 2049 2050) "b"))))
      (dolist (buffer (list child parent))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil) (kill-buffer))))
      (delete-file file))))

(defun romacs-inherited-archive--tar (name bytes)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert (tar-header-serialize (tar-new-regular-file-header name (length bytes)) t)
            bytes (make-string (+ 1024 (mod (- (length bytes)) 512)) 0))
    (buffer-string)))

(defun romacs-inherited-archive--filter (program bytes &rest args)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert bytes)
    (let ((coding-system-for-read 'no-conversion) (coding-system-for-write 'no-conversion))
      (should (zerop (apply #'call-process-region (point-min) (point-max) program t t nil args))))
    (buffer-string)))

(defun romacs-inherited-archive--bytes (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun romacs-inherited-archive--edit (member &optional nested)
  (let* ((dir (make-temp-file "member" t))
         (file (expand-file-name "outer.tar" dir))
         (make-backup-files nil)
         (data (if nested (romacs-inherited-archive--tar "page" "old") "old"))
         (gzip (string-suffix-p ".gz" member))
         (bytes (if gzip (romacs-inherited-archive--filter "gzip" data "-c") data))
         buffers)
    (unwind-protect
        (save-window-excursion
          (write-region (romacs-inherited-archive--tar member bytes) nil file nil 'silent)
          (switch-to-buffer (find-file-noselect file))
          (push (current-buffer) buffers)
          (dotimes (_ (if nested 2 1))
            (tar-extract)
            (push (current-buffer) buffers))
          (erase-buffer)
          (insert "manual page\n")
          (cl-letf (((symbol-function 'y-or-n-p) #'always)
                    ((symbol-function 'yes-or-no-p) #'always))
            (dolist (b buffers) (with-current-buffer b (save-buffer))))
          (should (equal (directory-files dir nil "^[^.#]") '("outer.tar")))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (let* ((size (tar-header-size (tar-header-block-tokenize 1 nil)))
                   (saved (buffer-substring 513 (+ 513 size)))
                   (plain (if gzip (romacs-inherited-archive--filter "gzip" saved "-dc") saved)))
              (should (equal "manual page\n" (if nested (substring plain 512 524) plain))))))
      (dolist (b buffers)
        (when (buffer-live-p b) (with-current-buffer b (set-buffer-modified-p nil) (kill-buffer))))
      (delete-directory dir t))))

(ert-deftest romacs-inherited-archive-compressed-member ()
  (romacs-inherited-archive--edit "m.1.gz"))

(ert-deftest romacs-inherited-archive-nested ()
  (romacs-inherited-archive--edit "inner.tar" t)
  (romacs-inherited-archive--edit "inner.tar.gz" t))

(ert-deftest romacs-inherited-archive-compressed-parent ()
  "The first member name looks like bzip2 data."
  (let ((file (make-temp-file "archive" nil ".tar.bz2")))
    (unwind-protect
        (progn
          (let ((jka-compr-inhibit t))
            (write-region (romacs-inherited-archive--filter "bzip2" (romacs-inherited-archive--tar "BZh" "a") "-c")
                          nil file nil 'silent))
          (with-current-buffer (find-file-noselect file)
            (tar-chmod-entry #o700)
            (save-buffer)
            (kill-buffer))
          (let ((data (romacs-inherited-archive--bytes file)))
            (should (equal (substring (romacs-inherited-archive--filter "bzip2" data "-dc") 0 3) "BZh"))))
      (delete-file file))))

(ert-deftest romacs-inherited-archive-greek ()
  (let ((file (make-temp-file "archive" nil ".tar")))
    (unwind-protect
        (progn
          (write-region (romacs-inherited-archive--tar "other" "a") nil file nil 'silent)
          (with-current-buffer (find-file-noselect file)
            (tar-new-entry "κόσμε" 0)
            (save-buffer)
            (kill-buffer))
          (should (equal (substring (romacs-inherited-archive--bytes file) 0 10)
                         (encode-coding-string "κόσμε" 'utf-8-unix))))
      (delete-file file))))

(defvar warm-restart-directory)

(defun romacs-inherited-archive--write-out (name data &optional restart)
  "Open NAME in a tar and write its DATA to an independent file."
  (let* ((dir (make-temp-file "write-out" t))
         (file (expand-file-name "outer.tar" dir))
         (copy (expand-file-name name dir))
         (tar-anal-blocksize nil)
         parent child)
    (unwind-protect
        (save-window-excursion
          (write-region (romacs-inherited-archive--tar name data) nil file nil 'silent)
          (switch-to-buffer (setq parent (find-file-noselect file)))
          (tar-extract)
          (setq child (current-buffer))
          (when restart
            (require 'warm-restart)
            (let* ((warm-restart-directory (expand-file-name "images" dir))
                   (draft (buffer-name))
                   (image (warm-restart-write)))
              (kill-buffer child)
              (warm-restart-restore-image image)
              (switch-to-buffer (setq child (get-buffer draft)))))
          (write-file copy)
          (should (file-exists-p copy))
          (should (equal data (romacs-inherited-archive--bytes copy)))
          (should-not (buffer-modified-p parent))
          (should-not tar-superior-buffer))
      (dolist (buffer (list child parent))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil) (kill-buffer))))
      (delete-directory dir t))))

(ert-deftest romacs-inherited-archive-write-out ()
  "Save As must write only the archive bytes and leave the parent alone."
  ;; One file a containing abc, generated with zip -X.
  (let ((zip (base64-decode-string
              "UEsDBBQACAAIADYlm10AAAAAAAAAAAMAAAABAAAAYUtMSgYAUEsHCMJBJDUFAAAAAwAAAFBLAQIe
AxQACAAIADYlm13CQSQ1BQAAAAMAAAABAAAAAAAAAAEAAACkgQAAAABhUEsFBgAAAAABAAEALwAAADQAAAAAAA==")))
    (romacs-inherited-archive--write-out "i.zip" zip)
    (romacs-inherited-archive--write-out "i.zip" zip t))
  (romacs-inherited-archive--write-out
   "i.tar" (romacs-inherited-archive--tar "page" "abc")))

(ert-deftest romacs-inherited-archive-directory-move ()
  "Dired must not detach a member as if the user had written it out."
  (require 'dired-aux)
  (let* ((dir (make-temp-file "move-parent" t))
         (old (expand-file-name "old" dir)) (new (expand-file-name "new" dir))
         (file (expand-file-name "outer.tar" old))
         parent child)
    (unwind-protect
        (save-window-excursion
          (make-directory old)
          (write-region (romacs-inherited-archive--tar "a" "abc") nil file nil 'silent)
          (switch-to-buffer (setq parent (find-file-noselect file)))
          (tar-extract)
          (setq child (current-buffer))
          (dired-rename-file old new nil)
          (should (eq tar-superior-buffer parent))
          (should (file-in-directory-p buffer-file-name new))
          (insert "d")
          (save-buffer)
          (should (buffer-modified-p parent))
          (with-current-buffer parent (save-buffer))
          (should (equal "dabc" (substring (romacs-inherited-archive--bytes (expand-file-name "outer.tar" new)) 512 516))))
      (dolist (buffer (list child parent))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil) (kill-buffer))))
      (delete-directory dir t))))

(ert-deftest romacs-inherited-archive-concatenated ()
  "Padding an edited archive must never overwrite a second archive."
  (let* ((file (make-temp-file "concat" nil ".tar"))
         (data (concat (romacs-inherited-archive--tar "a" "abc") (romacs-inherited-archive--tar "b" "def"))))
    (unwind-protect
        (progn
          (write-region data nil file nil 'silent)
          (with-current-buffer (find-file-noselect file)
            (tar-chmod-entry #o600)
            (unwind-protect
                (progn (should-error (save-buffer)) (should (buffer-modified-p))
                       (should (equal data (romacs-inherited-archive--bytes file))))
              (set-buffer-modified-p nil) (kill-buffer))))
      (delete-file file))))

(ert-deftest romacs-inherited-archive-sparse ()
  "A pax sparse map is not ordinary file content."
  (let ((records (romacs-inherited-archive-tests--pax
                  "GNU.sparse.major" "1" "GNU.sparse.minor" "0"
                  "GNU.sparse.name" "s" "GNU.sparse.realsize" "65536")))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert (romacs-inherited-archive-tests--archive
               `((:name "PaxHeader/s" :magic ,romacs-inherited-archive-tests--posix :type "x"
                  :size ,(romacs-inherited-archive-tests--size records))
                 ,records (:name "GNUSparseFile.0/s") "0\n" ,(make-string 1024 0))))
      (tar-mode)
      (should (string-match-p "sparse" (error-message-string (should-error (tar-get-descriptor))))))))

;;; romacs-inherited-archive-tests.el ends here
