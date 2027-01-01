;;; tar-mode.el --- simple editing of tar files  -*- lexical-binding:t -*-

;; Copyright (C) 1990-1991, 1993-2026 Free Software Foundation, Inc.

;; Author: Jamie Zawinski <jwz@lucid.com>
;; Maintainer: emacs-devel@gnu.org
;; Created: 04 Apr 1990
;; Keywords: unix

;; This file is part of Romacs.

;; Romacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; Romacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with Romacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; This package attempts to make dealing with Unix 'tar' archives easier.
;; When this code is loaded, visiting a file whose name ends in '.tar' will
;; cause the contents of that archive file to be displayed in a Dired-like
;; listing.  It is then possible to use the customary Dired keybindings to
;; extract sub-files from that archive, either by reading them into their own
;; editor buffers, or by copying them directly to arbitrary files on disk.
;; It is also possible to delete sub-files from within the tar file and write
;; the modified archive back to disk, or to edit sub-files within the archive
;; and re-insert the modified files into the archive.  See the documentation
;; string of tar-mode for more info.

;; This code now understands the extra fields that GNU tar adds to tar files.

;; Edit the original blocks in place so unrelated headers, extensions and
;; member contents survive without an unpack/repack cycle.

;;; Bugs:

;; - Avoid crypt.el with Tar mode.  The combination can lose data.
;; - Revert confirmation displays the raw data temporarily.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'arc-mode)

(defgroup tar nil
  "Simple editing of tar files."
  :prefix "tar-"
  :group 'data)

(defcustom tar-anal-blocksize 20
  "The blocksize of tar files written by Romacs, or nil, meaning don't care.
The blocksize of a tar file is not really the size of the blocks; rather, it is
the number of blocks written with one system call.  When tarring to a tape,
this is the size of the *tape* blocks, but when writing to a file, it doesn't
matter much.  The only noticeable difference is that if a tar file does not
have a blocksize of 20, tar will tell you that; all this really controls is
how many null padding bytes go on the end of the tar file."
  :type '(choice integer (const nil)))

(defcustom tar-update-datestamp nil
  "Non-nil means Tar mode should play fast and loose with sub-file datestamps.
If this is true, then editing and saving a tar file entry back into its
tar file will update its datestamp.  If false, the datestamp is unchanged.
You may or may not want this - it is good in that you can tell when a file
in a tar archive has been changed, but it is bad for the same reason that
editing a file in the tar archive at all is bad - the changed version of
the file never exists on disk."
  :type 'boolean)

(defcustom tar-mode-show-date nil
  "Non-nil means Tar mode should show the date/time of each subfile.
This information is useful, but it takes screen space away from file names."
  :type 'boolean)

(defcustom tar-copy-preserve-time nil
  "Non-nil means that Tar mode preserves the timestamp when copying files."
  :type 'boolean
  :version "27.1")

(defvar tar-parse-info nil)
(defvar tar-superior-buffer nil
  "Buffer containing the tar archive from which a member was extracted.")
(defvar tar-superior-descriptor nil
  "Tar descriptor for a member extracted from an archive.")
(defvar tar-file-name-coding-system nil)

(put 'tar-superior-buffer 'permanent-local t)
(put 'tar-superior-descriptor 'permanent-local t)

(defvar-local tar--compression nil
  "Compression method used to decode this member, if any.")
(put 'tar--compression 'permanent-local t)

(defvar tar-archive-from-tar nil
  "Non-nil if an arc-mode archive file is a member of a tar archive.")
(put 'tar-archive-from-tar 'permanent-local t)

;; Only the byte buffer is saved.  Keep the listing multibyte for file names.
(defvar-local tar-data-buffer nil
  "Buffer that holds the actual raw tar bytes.")

(defvar-local tar-data-swapped nil
  "If non-nil, `tar-data-buffer' indeed holds raw tar bytes.")

(defun tar-data-swapped-p ()
  "Return non-nil if the tar-data is in `tar-data-buffer'."
  (and tar-data-swapped (buffer-live-p tar-data-buffer)))

(defun tar-swap-data ()
  "Swap buffer contents between current buffer and `tar-data-buffer'.
Keep the visit's modified state with the current buffer."
  (let ((modified (buffer-modified-p)))
    (buffer-swap-text tar-data-buffer)
    (setq tar-data-swapped (not tar-data-swapped)
          files--contents-buffer (and tar-data-swapped tar-data-buffer))
    (restore-buffer-modified-p modified)))

;;; down to business.

(cl-defstruct (tar-header
            (:constructor nil)
            (:type vector)
            :named
            (:constructor
             make-tar-header (data-start name mode uid gid size date checksum
                              link-type link-name magic uname gname dmaj dmin)))
  data-start name mode uid gid size date checksum link-type link-name
  magic uname gname dmaj dmin
  ;; Start of the header can be nil (meaning it's 512 bytes before data-start)
  ;; or a marker (in case the header uses LongLink thingies).
  header-start)

(defconst tar-name-offset 0)
(defconst tar-mode-offset (+ tar-name-offset 100))
(defconst tar-uid-offset  (+ tar-mode-offset 8))
(defconst tar-gid-offset  (+ tar-uid-offset 8))
(defconst tar-size-offset (+ tar-gid-offset 8))
(defconst tar-time-offset (+ tar-size-offset 12))
(defconst tar-chk-offset  (+ tar-time-offset 12))
(defconst tar-linkp-offset (+ tar-chk-offset 8))
(defconst tar-link-offset (+ tar-linkp-offset 1))
;;; GNU-tar specific slots.
(defconst tar-magic-offset (+ tar-link-offset 100))
(defconst tar-uname-offset (+ tar-magic-offset 8))
(defconst tar-gname-offset (+ tar-uname-offset 32))
(defconst tar-dmaj-offset (+ tar-gname-offset 32))
(defconst tar-dmin-offset (+ tar-dmaj-offset 8))
(defconst tar-prefix-offset (+ tar-dmin-offset 8))
(defconst tar-end-offset (+ tar-prefix-offset 155))

(defun tar-roundup-512 (s)
  "Round S up to the next multiple of 512."
  (ash (ash (+ s 511) -9) 9))

;; Reference:
;; https://pubs.opengroup.org/onlinepubs/9699919799/utilities/pax.html#tag_20_92_13_02
(defconst pax-extended-attribute-record-regexp
  ;; We omit attributes that are "reserved" by Posix, since no
  ;; processing has been defined for them.
  "\\([0-9]+\\) \\(gid\\|gname\\|hdrcharset\\|linkpath\\|mtime\\|path\\|size\\|uid\\|uname\\)="
  "Regular expression for looking up extended attributes in a
Posix-standard pax extended header of a tar file.
Only attributes that `tar-mode' can grok are mentioned.")

(defconst pax-gid-index 0)
(defconst pax-gname-index 1)
(defconst pax-linkpath-index 2)
(defconst pax-mtime-index 3)
(defconst pax-path-index 4)
(defconst pax-size-index 5)
(defconst pax-uid-index 6)
(defconst pax-uname-index 7)
(defsubst pax-header-gid (attr-vec)
  (aref attr-vec pax-gid-index))
(defsubst pax-header-gname (attr-vec)
  (aref attr-vec pax-gname-index))
(defsubst pax-header-linkpath (attr-vec)
  (aref attr-vec pax-linkpath-index))
(defsubst pax-header-mtime (attr-vec)
  (aref attr-vec pax-mtime-index))
(defsubst pax-header-path (attr-vec)
  (aref attr-vec pax-path-index))
(defsubst pax-header-size (attr-vec)
  (aref attr-vec pax-size-index))
(defsubst pax-header-uid (attr-vec)
  (aref attr-vec pax-uid-index))
(defsubst pax-header-uname (attr-vec)
  (aref attr-vec pax-uid-index))

(defsubst pax-decode-string (str coding)
  (if str
      (decode-coding-string str coding)
    str))

(defvar tar-attr-vector (make-vector 8 nil))
(defun tar-parse-pax-extended-header (pos &optional bytes)
  "Parse a pax external header of a Posix-format tar file."
  (let ((end (+ pos (or bytes 512)))
        (result tar-attr-vector)
        (coding 'utf-8-unix)
        attr value record-len value-len)
    (fillarray result nil)
    (goto-char pos)
    (while (and (< pos end)
                (re-search-forward pax-extended-attribute-record-regexp
                                   end 'move))
      (setq record-len (string-to-number (match-string 1))
            attr (match-string 2)
            value-len (- record-len
                         (length (match-string 1))
                         1
                         (length (match-string 2))
                         2)
            value (buffer-substring (point) (+ (point) value-len)))
      (setq pos (goto-char (+ (point) value-len 1)))
      (cond
       ((equal attr "gid")
        (aset result pax-gid-index value))
       ((equal attr "gname")
        (aset result pax-gname-index value))
       ((equal attr "linkpath")
        (aset result pax-linkpath-index value))
       ((equal attr "mtime")
        (aset result pax-mtime-index (string-to-number value)))
       ((equal attr "path")
        (aset result pax-path-index value))
       ((equal attr "size")
        (aset result pax-size-index value))
       ((equal attr "uid")
        (aset result pax-uid-index value))
       ((equal attr "uname")
        (aset result pax-uname-index value))
       ((equal attr "hdrcharset")
        (setq coding (if (equal value "BINARY") 'no-conversion 'utf-8-unix))))
      (setq pos (+ pos (skip-chars-forward "\000"))))
    ;; Decode string-valued attributes.
    (aset result pax-gname-index
          (pax-decode-string (aref result pax-gname-index) coding))
    (aset result pax-linkpath-index
          (pax-decode-string (aref result pax-linkpath-index) coding))
    (aset result pax-path-index
          (pax-decode-string (aref result pax-path-index) coding))
    (aset result pax-uname-index
          (pax-decode-string (aref result pax-uname-index) coding))
    result))

(defun tar-header-block-tokenize (pos coding &optional disable-slash)
  "Return the `tar-header' of the header block at POS, or nil at an empty one.
Signal an error if the buffer ends inside the block.  For a GNU tar
@LongLink or a pax extended header, return the header of the entry
it describes, with the long name or the extended attributes applied.
CODING is our best guess for decoding non-ASCII file names.
DISABLE-SLASH, if non-nil, means don't decide an entry is a directory
based on the trailing slash, only based on the \"link-type\" field
of the file header.  This is used for \"old GNU tar\" format."
  (if (> (+ pos 512) (point-max)) (error "Malformed Tar header"))
  (cl-assert (zerop (mod (- pos (point-min)) 512)))
  (cl-assert (not enable-multibyte-characters))
  (let ((block (buffer-substring pos (+ pos 512))))
    ;; Bytes 0 and 101 tell an empty block without scanning all 512.
    (when (or (/= 0 (aref block 0)) (/= 0 (aref block 101)))
      (tar--block-header block (+ pos 512) coding disable-slash))))

(defun tar--block-header (block data-start coding disable-slash)
  "Return the `tar-header' that the header BLOCK describes.
DATA-START is the position just after BLOCK.  CODING and DISABLE-SLASH
are as in `tar-header-block-tokenize'."
  ;; Keep this order: the fields in block order, the prefix, the name
  ;; and link decoded, then the slash test.  It fixes the match data and
  ;; the `last-coding-system-used' that callers are left with.
  (let* ((magic (car (member (substring block tar-magic-offset
                                        (- tar-uname-offset 2))
                             ;; GNU, then POSIX; two version bytes follow.
                             '("ustar " "ustar\0"))))
         (raw-name (tar--block-field block tar-name-offset tar-mode-offset))
         (raw-link (tar--block-field block tar-link-offset
                                     (1- tar-magic-offset)))
         (uname (tar--block-field block tar-uname-offset (1- tar-gname-offset)))
         (gname (tar--block-field block tar-gname-offset (1- tar-dmaj-offset)))
         (name (decode-coding-string (tar--block-path block magic raw-name)
                                     coding))
         (link (decode-coding-string raw-link coding))
         (type (tar--block-link-type block name disable-slash)))
    (cond
     ;; Some POSIX archives use @LongLink too, not only GNU ones.
     ((and magic (equal name "././@LongLink"))
      (tar--long-link-header block data-start coding))
     ;; FIXME: support ?g as well.
     ((and magic (eq type (- ?x ?0))) (tar--pax-header data-start coding (tar-parse-octal-integer block tar-size-offset tar-time-offset)))
     (t (make-tar-header
         (copy-marker data-start nil) name
         (tar-parse-octal-integer block tar-mode-offset tar-uid-offset)
         (tar-parse-octal-integer block tar-uid-offset tar-gid-offset)
         (tar-parse-octal-integer block tar-gid-offset tar-size-offset)
         (tar-parse-octal-integer block tar-size-offset tar-time-offset)
         (tar-parse-octal-integer block tar-time-offset tar-chk-offset)
         (tar-parse-octal-integer block tar-chk-offset tar-linkp-offset)
         type link magic
         (and magic (decode-coding-string uname coding))
         (and magic (decode-coding-string gname coding))
         (tar-parse-octal-integer block tar-dmaj-offset tar-dmin-offset)
         (tar-parse-octal-integer block tar-dmin-offset tar-prefix-offset))))))

(defun tar--block-nul (block start)
  "Return the index of the first NUL in BLOCK at or after START, or nil."
  ;; Not `string-search': the match data is kept (see `tar--block-header').
  (and (string-match "[^\000]*\000" block start) (1- (match-end 0))))

(defun tar--block-field (block start end)
  "Return BLOCK's bytes from START up to its first NUL, or to END if sooner."
  (substring block start (min end (or (tar--block-nul block start) end))))

(defun tar--block-path (block magic name)
  "Return NAME, the name field of BLOCK, under BLOCK's prefix field if any.
Only a POSIX block, whose MAGIC is \"ustar\\0\", has a prefix field."
  (let ((end (and (equal magic "ustar\0")
                  (tar--block-nul block tar-prefix-offset))))
    (if (and end (> end tar-prefix-offset))
        (concat (substring block tar-prefix-offset end) "/" name)
      name)))

(defun tar--block-link-type (block name disable-slash)
  "Return the link type of the header BLOCK, nil for a regular file.
A regular file whose decoded NAME ends in a slash is a directory, type
5, unless DISABLE-SLASH."
  (let ((type (aref block tar-linkp-offset)))
    (cond ((not (memq type '(0 ?0))) (- type ?0))
          ((and (not disable-slash) (string-match "/\\'" name)) 5))))

(defun tar--long-link-header (block data-start coding)
  "Return the header after the GNU tar @LongLink header BLOCK, renamed.
The long name starts at DATA-START.  It names the next entry when
BLOCK's link type is \"L\" and that entry's link target when \"K\"."
  (let* ((size (tar-parse-octal-integer block tar-size-offset tar-time-offset))
         ;; -1 so as to strip the terminating 0 byte.
         (long (decode-coding-string
                (buffer-substring data-start (+ data-start size -1)) coding))
         ;; Not a directory by a trailing slash: the truncated name
         ;; might by chance end in one.
         (header (tar-header-block-tokenize
                  (+ data-start (tar-roundup-512 size)) coding
                  'ignore-trailing-slash)))
    (pcase (aref block tar-linkp-offset)
      (?L (setf (tar-header-name header) long))
      (?K (setf (tar-header-link-name header) long))
      (_ (message "Unrecognized GNU Tar @LongLink format")))
    (when (and (null (tar-header-link-type header)) (string-match "/\\'" long))
      (setf (tar-header-link-type header) 5))
    (setf (tar-header-header-start header) (copy-marker (- data-start 512) t))
    header))

(defun tar--pax-header (data-start coding bytes)
  "Return the header after a pax extended header, overridden by its records.
The records start at DATA-START."
  ;; Read every attribute before the next header's parse can refill the
  ;; shared vector that `tar-parse-pax-extended-header' returns.
  (let* ((sparse (save-excursion
                   (goto-char data-start)
                   (re-search-forward "\\(?:\\=\\|^\\)[0-9]+ GNU\\.sparse\\." (+ data-start bytes) t)))
         (attrs (tar-parse-pax-extended-header data-start bytes))
         (gid (pax-header-gid attrs))
         (gname (pax-header-gname attrs))
         (linkpath (pax-header-linkpath attrs))
         (mtime (pax-header-mtime attrs))
         (path (pax-header-path attrs))
         (size (pax-header-size attrs))
         (uid (pax-header-uid attrs))
         (uname (pax-header-uname attrs))
         (header (tar-header-block-tokenize (+ data-start (tar-roundup-512 bytes)) coding
                                            'ignore-trailing-slash)))
    ;; Like GNU type S, the stored payload needs a hole map to decode it.
    (when sparse (setf (tar-header-link-type header) (- ?S ?0)))
    (when gid (setf (tar-header-gid header) gid))
    (when gname (setf (tar-header-gname header) gname))
    (when linkpath (setf (tar-header-link-name header) linkpath))
    (when mtime (setf (tar-header-date header) mtime))
    (when path (setf (tar-header-name header) path))
    (when size (setf (tar-header-size header) size))
    (when uid (setf (tar-header-uid header) uid))
    (when uname (setf (tar-header-uname header) uname))
    header))

;; Pseudo-field.
(defun tar-header-data-end (descriptor)
  (let* ((data-start (tar-header-data-start descriptor))
         (link-type (tar-header-link-type descriptor))
         (size (tar-header-size descriptor)))
    (+ data-start
       ;; Ignore size for files of type 1-6
       (if (and (not (memq link-type '(1 2 3 4 5 6))) (> size 0))
           (tar-roundup-512 size)
         0))))

(defun tar-parse-octal-integer (string &optional start end)
  (if (null start) (setq start 0))
  (if (null end) (setq end (length string)))
  (if (= (aref string start) 0)
      0
    (let ((n 0))
      (while (< start end)
	(setq n (if (< (aref string start) ?0) n
		  (+ (* n 8) (- (aref string start) ?0)))
	      start (1+ start)))
      n)))

(defun tar-parse-octal-integer-safe (string)
  (if (zerop (length string)) (error "Empty string"))
  (mapc (lambda (c)
	  (if (or (< c ?0) (> c ?7))
	      (error "`%c' is not an octal digit" c)))
	string)
  (tar-parse-octal-integer string))

(defun tar-new-regular-file-header (filename &optional size time)
  "Return a Tar header for a regular file.
The header will lack a proper checksum; use `tar-header-block-checksum'
to compute one, or request `tar-header-serialize' to do that.

Other `tar-mode' facilities may also require the data-start header
field to be set to a valid value.

If SIZE is not given or nil, it defaults to 0.
If TIME is not given or nil, assume now."
  (make-tar-header
   nil
   filename
   #o644 0 0 (or size 0)
   (or time (current-time))
   nil				; checksum
   nil nil
   nil nil nil nil nil))

(defun tar--pad-to (pos)
  (make-string (+ pos (- (point)) (point-min)) 0))

(defun tar--put-at (pos val &optional fmt mask)
  (when val
    (insert (tar--pad-to pos)
	    (if fmt
		(format fmt (if mask (logand mask val) val))
	      val))))

(defun tar-header-serialize (header &optional update-checksum)
  "Return the serialization of a Tar HEADER as a string.
This function calls `tar-header-block-check-checksum' to ensure the
checksum is correct.

If UPDATE-CHECKSUM is non-nil, update HEADER with the newly-computed
checksum before doing the check."
  (let ((name (tar--name (tar-header-name header) 100)))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert name)
      (tar--put-at tar-mode-offset (tar-header-mode header) "%6o\0 " #o777777)
      (tar--put-at tar-uid-offset  (tar-header-uid  header) "%6o\0 " #o777777)
      (tar--put-at tar-gid-offset  (tar-header-gid  header) "%6o\0 " #o777777)
      (tar--put-at tar-size-offset (tar-header-size header) "%11o ")
      (insert (tar--pad-to tar-time-offset)
              (tar-octal-time (tar-header-date header))
              " ")
      ;; Omit tar-header-checksum (tar-chk-offset) for now.
      (tar--put-at   tar-linkp-offset (tar-header-link-type header))
      (tar--put-at   tar-link-offset  (tar-header-link-name header))
      (when (tar-header-magic header)
        (tar--put-at tar-magic-offset (tar-header-magic header))
        (tar--put-at tar-uname-offset (tar-header-uname header))
        (tar--put-at tar-gname-offset (tar-header-gname header))
        (tar--put-at tar-dmaj-offset (tar-header-dmaj header) "%7o\0" #o7777777)
        (tar--put-at tar-dmin-offset (tar-header-dmin header) "%7o\0" #o7777777))
      (tar--put-at 512 "")
      (let* ((block (buffer-string)) (sum (tar--seal block)))
        (if update-checksum (setf (tar-header-checksum header) sum)
          (tar-header-block-check-checksum block (tar-header-checksum header)
                                           (tar-header-name header)))
        block))))

(defun tar-header-block-checksum (string)
  "Compute and return a tar-acceptable checksum for this block."
  (cl-assert (not (multibyte-string-p string)))
  (let ((sum (* 32 8)))
    (dotimes (i 512)
      (unless (<= tar-chk-offset i (1- tar-linkp-offset))
        (setq sum (+ sum (aref string i)))))
    sum))

(defun tar-header-block-check-checksum (hblock desired-checksum file-name)
  "Beep and print a warning if the checksum doesn't match."
  (if (not (= desired-checksum (tar-header-block-checksum hblock)))
      (progn (beep) (message "Invalid checksum for file %s!" file-name))))

(defun tar-clip-time-string (time)
  (declare (obsolete format-time-string "27.1"))
  (let ((system-time-locale "C"))
    (format-time-string " %b %e %H:%M %Y" time)))

(defun tar-grind-file-mode (mode)
  "Construct a `rw-r--r--' string indicating MODE.
MODE should be an integer which is a file mode value.
For instance, if mode is #o700, then it produces `rwx------'."
  (declare (obsolete file-modes-number-to-symbolic "28.1"))
  (substring (file-modes-number-to-symbolic mode) 1))

(defun tar-header-block-summarize (tar-hblock &optional mod-p)
  "Return a line similar to the output of `tar -vtf'."
  (let ((name (tar-header-name tar-hblock))
	(mode (tar-header-mode tar-hblock))
	(uid (tar-header-uid tar-hblock))
	(gid (tar-header-gid tar-hblock))
	(uname (tar-header-uname tar-hblock))
	(gname (tar-header-gname tar-hblock))
	(size (tar-header-size tar-hblock))
	(time (tar-header-date tar-hblock))
	;; (ck (tar-header-checksum tar-hblock))
	(type (tar-header-link-type tar-hblock))
	(link-name (tar-header-link-name tar-hblock)))
    (format "%c%s %7s/%-7s %7s%s %s%s"
	    (if mod-p ?* ? )
	    (file-modes-number-to-symbolic
	     mode
	     (cond ((or (eq type nil) (eq type 0)) ?-)
		   ((eq type 1) ?h)	; link
		   ((eq type 2) ?l)	; symlink
		   ((eq type 3) ?c)	; char special
		   ((eq type 4) ?b)	; block special
		   ((eq type 5) ?d)	; directory
		   ((eq type 6) ?p)	; FIFO/pipe
		   ((eq type 20) ?*)	; directory listing
		   ((eq type 28) ?L)	; next has longname
		   ((eq type 29) ?M)	; multivolume continuation
		   ((eq type 35) ?S)	; sparse
		   ((eq type 38) ?V)	; volume header
		   ((eq type 55) ?H)	; pax global extended header
		   ((eq type 72) ?X)	; pax extended header
		   (t ?\s)
		   ))
	    (if (= 0 (length uname)) uid uname)
	    (if (= 0 (length gname)) gid gname)
	    size
	    (if tar-mode-show-date
                (format-time-string " %Y-%m-%d %H:%M" time)
              "")
	    (propertize name
			'mouse-face 'highlight
			'help-echo "mouse-2: extract this file into a buffer")
	    (if (or (eq type 1) (eq type 2))
		(concat (if (= type 1) " ==> " " --> ") link-name)
	      ""))))

(defun tar-untar-buffer ()
  "Extract all archive members in the tar-file into the current directory."
  (interactive)
  ;; FIXME: make it work even if we're not in tar-mode.
  (let ((data-buf (if (tar-data-swapped-p) tar-data-buffer
                    (current-buffer)))
        (reporter (make-progress-reporter "Extracting")))
    (with-current-buffer data-buf
      (cl-assert (not enable-multibyte-characters)))
    (dolist (descriptor tar-parse-info)
      (let* ((orig (tar-header-name descriptor))
	     ;; Note that default-directory may have different values
	     ;; in the tar-mode and data buffers, so we stick to the
	     ;; absolute file name from now on.
	     (name (expand-file-name orig))
             (dir (if (eq (tar-header-link-type descriptor) 5)
                      name
                    (file-name-directory name)))
             (link-desc (tar--describe-as-link descriptor))
             (start (tar-header-data-start descriptor))
             (end (+ start (tar-header-size descriptor))))
        (unless (file-directory-p name)
          (progress-reporter-update reporter name)
          (if (and dir (not (file-exists-p dir)))
              (make-directory dir t))
          (unless (file-directory-p name)
	    (with-current-buffer data-buf
              (let ((coding-system-for-write 'no-conversion)
                    (write-region-inhibit-fsync t))
                (when link-desc
                  (lwarn '(tar link) :warning
                         "Extracted `%s', %s, as a normal file"
                         name link-desc))
                (write-region start end name nil :nomessage)))
            (set-file-modes name (tar-header-mode descriptor))))))
    (progress-reporter-done reporter)))

(defun tar-summarize-buffer ()
  "Parse the contents of the tar file in the current buffer."
  (cl-assert (tar-data-swapped-p))
  (let* ((modified (buffer-modified-p))
         (result '())
         (pos (point-min))
	 (coding tar-file-name-coding-system)
         (progress-reporter
          (with-current-buffer tar-data-buffer
            (make-progress-reporter "Parsing tar file..."
                                    (point-min) (point-max))))
         descriptor)
    (with-current-buffer tar-data-buffer
      (while (and (< pos (point-max))
                  (setq descriptor (tar-header-block-tokenize pos coding)))
        (let ((size (tar-header-size descriptor)))
          (if (< size 0)
              (error "%s has size %s - corrupted"
                     (tar-header-name descriptor) size)))
        (push descriptor result)
        (setq pos (tar-header-data-end descriptor))
        (progress-reporter-update progress-reporter pos)))

    (setq-local tar-parse-info (nreverse result))
    ;; A tar file should end with a block or two of nulls,
    ;; but let's not get a fatal error if it doesn't.
    (if (null descriptor)
        (progress-reporter-done progress-reporter)
      (message "Warning: premature EOF parsing tar file"))
    (goto-char (point-min))
    (let ((create-lockfiles nil) ; avoid changing dir mtime by lock_file
	  (inhibit-read-only t)
          (total-summaries
           (mapconcat #'tar-header-block-summarize tar-parse-info "\n")))
      (insert total-summaries "\n")
      (goto-char (point-min))
      (restore-buffer-modified-p modified))))

(defvar-keymap tar-mode-map
  :doc "Local keymap for Tar mode listings."
  :full t :suppress t
  "SPC"    #'tar-next-line
  "C"      #'tar-copy
  "d"      #'tar-flag-deleted
  "C-d"    #'tar-flag-deleted
  "e"      #'tar-extract
  "f"      #'tar-extract
  "RET"    #'tar-extract
  "g"      #'revert-buffer
  "n"      #'tar-next-line
  "C-n"    #'tar-next-line
  "<down>" #'tar-next-line
  "o"      #'tar-extract-other-window
  "p"      #'tar-previous-line
  "C-p"    #'tar-previous-line
  "<up>"   #'tar-previous-line
  "I"      #'tar-new-entry
  "R"      #'tar-rename-entry
  "u"      #'tar-unflag
  "v"      #'tar-view
  "x"      #'tar-expunge
  "DEL"    #'tar-unflag-backwards
  "E"      #'tar-extract-other-window
  "M"      #'tar-chmod-entry
  "G"      #'tar-chgrp-entry
  "O"      #'tar-chown-entry

  ;; Let mouse-1 follow the link.
  "<follow-link>" 'mouse-face
  "<mouse-2>"     #'tar-mouse-extract

  ;; Get rid of the Edit menu bar item to save space.
  "<menu-bar> <edit>" #'undefined)

(easy-menu-define tar-mode-immediate-menu tar-mode-map
  "Immediate menu for Tar mode."
  '("Immediate"
    ["Find This File" tar-extract]
    ["Find in Other Window" tar-extract-other-window]
    ["Display in Other Window" tar-display-other-window]
    ["View This File" tar-view]))

(easy-menu-define tar-mode-mark-menu tar-mode-map
  "Mark menu for Tar mode."
  '("Mark"
    ["Unflag" tar-unflag]
    ["Flag" tar-flag-deleted]
    ["Unmark All" tar-clear-modification-flags]))

(easy-menu-define tar-mode-operate-menu tar-mode-map
  "Operate menu for Tar mode."
  '("Operate"
    ["Expunge Marked Files" tar-expunge]
    ["Copy to..." tar-copy]
    ["Rename to..." tar-rename-entry]
    ["Change Mode..." tar-chmod-entry]
    ["Change Group..." tar-chgrp-entry]
    ["Change Owner..." tar-chown-entry]))


;; tar mode is suitable only for specially formatted data.
(put 'tar-mode 'mode-class 'special)
(put 'tar-subfile-mode 'mode-class 'special)

(defun tar-change-major-mode-hook ()
  ;; Bring the actual Tar data back into the main buffer.
  (when (tar-data-swapped-p) (tar-swap-data))
  ;; Throw away the summary.
  (when (buffer-live-p tar-data-buffer) (kill-buffer tar-data-buffer)))

(defun tar-mode-kill-buffer-hook ()
  (if (buffer-live-p tar-data-buffer) (kill-buffer tar-data-buffer)))

;;;###autoload
(define-derived-mode tar-mode special-mode "Tar"
  "Major mode for viewing a tar file as a dired-like listing of its contents.
You can move around using the usual cursor motion commands.
Letters no longer insert themselves.\\<tar-mode-map>
Type \\[tar-extract] to pull a file out of the tar file and into its own buffer;
or click mouse-2 on the file's line in the Tar mode buffer.
Type \\[tar-copy] to copy an entry from the tar file into another file on disk.

If you edit a sub-file of this archive (as with the \\[tar-extract] command) and
save it with \\[save-buffer], the contents of that buffer will be
saved back into the tar-file buffer; in this way you can edit a file
inside of a tar archive without extracting it and re-archiving it.

See also: variables `tar-update-datestamp' and `tar-anal-blocksize'.
\\{tar-mode-map}"
  (and buffer-file-name
       (file-writable-p buffer-file-name)
       (setq buffer-read-only nil))    ; undo what `special-mode' did
  (make-local-variable 'tar-parse-info)
  (setq-local require-final-newline nil) ; binary data, dude...
  (setq-local local-enable-local-variables nil)
  (setq-local next-line-add-newlines nil)
  (setq-local tar-file-name-coding-system
              (or file-name-coding-system
	          default-file-name-coding-system
	          locale-coding-system))
  (buffer-disable-undo)
  (widen)
  ;; Now move the Tar data into an auxiliary buffer, so we can use the main
  ;; buffer for the summary.
  (cl-assert (not (tar-data-swapped-p)))
  (setq-local revert-buffer-function #'tar-mode-revert)
  (add-hook 'after-set-visited-file-name-hook #'tar--visit-file nil t)
  ;; Recovery always gets a separate file, even when visited auto-save
  ;; was requested before the mode was selected.
  (setq-local auto-save-visited-file-name nil)
  (when (and buffer-file-name (or buffer-auto-save-file-name auto-save-default))
    (auto-save-mode 1))
  (setq-local file-precious-flag 'require-rename)
  (setq-local file-preserve-symlinks-on-save t)
  (add-hook 'write-contents-functions #'tar--prepare-save nil t)
  (add-hook 'kill-buffer-hook #'tar-mode-kill-buffer-hook nil t)
  (add-hook 'change-major-mode-hook #'tar-change-major-mode-hook nil t)
  ;; Tar data is made of bytes, not chars.
  (set-buffer-multibyte nil)            ;Hopefully a no-op.
  (setq-local tar-data-buffer (generate-new-buffer
                               (format " *tar-data %s*"
                                       (file-name-nondirectory
                                        (or buffer-file-name (buffer-name))))))
  (condition-case err
      ;; Generating the listing is not an edit of the visited file.  A
      ;; restored visit may already know a newer version is on disk.
      (let ((buffer-file-truename nil))
        (tar-swap-data)
        (tar-summarize-buffer)
        (tar-next-line 0))
    (error
     ;; If summarizing caused an error, then maybe the buffer doesn't contain
     ;; tar data.  Rather than show a mysterious empty buffer, let's
     ;; revert to fundamental-mode.
     (fundamental-mode)
     (signal err))))

(define-minor-mode tar-subfile-mode
  "Minor mode for editing an element of a tar-file.

This mode arranges for \"saving\" this buffer to write the data
into the tar-file buffer that it came from.  The changes will
actually appear on disk when you save the tar-file's buffer."
  :lighter nil
  (unless tar-superior-buffer (error "This buffer is not an element of a tar file"))
  (if tar-subfile-mode
      (progn
        (add-hook 'write-file-functions #'tar-subfile-save-buffer nil t)
        (add-hook 'after-set-visited-file-name-hook #'tar--visit-file nil t)
        (auto-save-mode -1))
    (remove-hook 'write-file-functions #'tar-subfile-save-buffer t)))

(defun tar--visit-file ()
  "Follow a new file visit after its member writer has been removed."
  (when tar-superior-buffer
    (setq tar-subfile-mode nil tar-superior-buffer nil tar-superior-descriptor nil
          tar--compression nil)
    (kill-local-variable 'tar-archive-from-tar)
    (when (derived-mode-p 'archive-mode)
      (add-hook 'write-contents-functions #'archive-write-file nil t)))
  ;; A new visit also clears the buffer's revert function.
  (when (derived-mode-p 'tar-mode)
    (setq-local revert-buffer-function #'tar-mode-revert)))

(put 'tar--visit-file 'permanent-local-hook t)

(defun tar-mode-revert (&optional no-auto-save no-confirm)
  "Rebuild the listing only after a confirmed revert."
  (unwind-protect
      (let ((revert-buffer-function nil))
        (when (tar-data-swapped-p) (tar-swap-data))
        (when (revert-buffer no-auto-save no-confirm 'preserve-modes)
          (when (buffer-live-p tar-data-buffer) (kill-buffer tar-data-buffer))
          (tar-mode)
          t))
    (unless (tar-data-swapped-p) (tar-swap-data))))

(defun tar-next-line (arg)
  "Move cursor vertically down ARG lines and to the start of the filename."
  (interactive "p")
  (forward-line arg)
  (goto-char (or (next-single-property-change (point) 'mouse-face) (point))))

(defun tar-previous-line (arg)
  "Move cursor vertically up ARG lines and to the start of the filename."
  (interactive "p")
  (tar-next-line (- arg)))

(defun tar-current-position ()
  "Return the `tar-parse-info' index for the current line."
  (count-lines (point-min) (line-beginning-position)))

(defun tar-current-descriptor (&optional noerror)
  "Return the tar-descriptor of the current line, or signals an error."
  ;; I wish lines had plists, like in ZMACS...
  (or (nth (tar-current-position)
	   tar-parse-info)
      (if noerror
	  nil
	  (error "This line does not describe a tar-file entry"))))

(defun tar--describe-as-link (descriptor)
  (let ((link-p (tar-header-link-type descriptor)))
    (if link-p
	(cond ((eq link-p 5) "a directory")
              ((eq link-p 20) "a tar directory header")
              ((eq link-p 28) "a next has longname")
              ((eq link-p 29) "a multivolume-continuation")
              ((eq link-p 35) "a sparse entry")
              ((eq link-p 38) "a volume header")
              ((eq link-p 55) "a pax global extended header")
              ((eq link-p 72) "a pax extended header")
              (t "a link")))))

(defun tar--check-descriptor (descriptor)
  (let ((link-desc (tar--describe-as-link descriptor)))
    (when link-desc
      (error "This is %s, not a real file" link-desc))))

(defun tar-get-descriptor ()
  (let* ((descriptor (tar-current-descriptor))
	 (size (tar-header-size descriptor)))
    (tar--check-descriptor descriptor)
    (if (zerop size) (message "This is a zero-length file"))
    descriptor))

(defun tar-get-file-descriptor (file)
  ;; Used by package.el.
  (let ((desc ()))
    (dolist (hdr tar-parse-info)
      (when (equal file (tar-header-name hdr))
        (setq desc hdr)))
    (tar--check-descriptor desc)
    desc))

(defun tar-mouse-extract (event)
  "Extract a file whose tar directory line you click on."
  (interactive "e")
  (with-current-buffer (window-buffer (posn-window (event-end event)))
    (save-excursion
      (goto-char (posn-point (event-end event)))
      ;; Just make sure this doesn't get an error.
      (tar-get-descriptor)))
  (select-window (posn-window (event-end event)))
  (goto-char (posn-point (event-end event)))
  (tar-extract))

(defun tar-file-name-handler (op &rest args)
  "Helper function for `tar-extract'."
  (or (eq op 'file-exists-p)
      (let ((file-name-handler-alist nil))
	(apply op args))))

(defun tar--extract (descriptor)
  "Decode DESCRIPTOR into a new buffer without changing the archive."
  (let* ((name (tar-header-name descriptor))
         (start (tar-header-data-start descriptor))
         (end (+ start (tar-header-size descriptor)))
         (target (format "%s (%s)" (file-name-nondirectory name) (buffer-name))))
    (with-current-buffer tar-data-buffer
      (save-restriction
        (narrow-to-region start end)
        (goto-char start)
        (let ((coding (or coding-system-for-read
                          (and set-auto-coding-function
                               (funcall set-auto-coding-function name (- end start)))
                          (let ((file-name-handler-alist '(("" . tar-file-name-handler))))
                            (car (find-operation-coding-system
                                  'insert-file-contents (cons name (current-buffer)) t))))))
          (when (or (not coding) (eq (coding-system-type coding) 'undecided))
            (setq coding (detect-coding-region start end t)))
          (let ((buffer (generate-new-buffer target)))
            (with-current-buffer buffer
              (when (coding-system-get coding :for-unibyte) (set-buffer-multibyte nil))
              (setq buffer-undo-list t))
            (decode-coding-region start end coding buffer)
            (with-current-buffer buffer (setq buffer-undo-list nil))
            buffer))))))

(defun tar-goto-file (file)
  "Go to FILE in the current buffer.
FILE should be a relative file name.  If FILE can't be found,
return nil.  Otherwise point is returned."
  (let ((start (point))
        found)
    (goto-char (point-min))
    (while (and (not found)
                (not (eobp)))
      (forward-line 1)
      (when-let* ((descriptor (ignore-errors (tar-get-descriptor))))
        (when (equal (tar-header-name descriptor) file)
          (setq found t))))
    (if (not found)
        (progn
          (goto-char start)
          nil)
      (point))))

(defun tar-next-file-displayer (file regexp n)
  "Return a closure to display the next file after FILE that matches REGEXP."
  (let ((short (replace-regexp-in-string "\\`.*!" "" file))
        next)
    ;; The tar buffer chops off leading "./", so do the same
    ;; here.
    (setq short (replace-regexp-in-string "\\`\\./" "" file))
    (tar-goto-file short)
    (while (and (not next)
                ;; Stop if we reach the end/start of the buffer.
                (if (> n 0)
                    (not (eobp))
                  (not (save-excursion
                         (beginning-of-line)
                         (bobp)))))
      (tar-next-line n)
      (when-let* ((descriptor (ignore-errors (tar-get-descriptor))))
        (let ((candidate (tar-header-name descriptor))
              (buffer (current-buffer)))
          (when (and candidate
                     (string-match-p regexp candidate))
            (setq next (lambda ()
                         (kill-buffer (current-buffer))
                         (switch-to-buffer buffer)
                         (tar-extract)))))))
    (unless next
      ;; If we didn't find a next/prev file, then restore
      ;; point.
      (tar-goto-file short))
    next))

(defun tar-extract (&optional other-window-p)
  "In Tar mode, extract this entry of the tar file into its own buffer."
  (interactive)
  (let* ((view-p (eq other-window-p 'view))
	 (descriptor (tar-get-descriptor))
	 (name (tar-header-name descriptor))
         (tar-buffer (current-buffer))
         (compression (and auto-compression-mode (jka-compr-get-compression-info name)))
         (read-only-p (or buffer-read-only view-p))
         ;; Keep the parent out of the basename used to choose a mode.
         (new-buffer-file-name
          (expand-file-name (concat (buffer-name) "!" (unless (string-search "/" name) "./") name)))
         (buffer (get-file-buffer new-buffer-file-name))
         (just-created nil))
    (unless (and buffer (eq descriptor (buffer-local-value 'tar-superior-descriptor buffer)))
      (setq buffer (tar--extract descriptor))
      (setq just-created t)
      (with-current-buffer buffer
        (goto-char (point-min))
        (setq buffer-file-name new-buffer-file-name
              buffer-file-truename (abbreviate-file-name buffer-file-name))
        (archive-try-jka-compr)
        (set-buffer-file-coding-system last-coding-system-used t)
        (setq default-directory (buffer-local-value 'default-directory tar-buffer))
        (set-buffer-modified-p nil)
        (normal-mode)                   ; pick a mode.
        (when (derived-mode-p 'archive-mode)
          (remove-hook 'write-contents-functions #'archive-write-file t)
          (setq-local tar-archive-from-tar t))
        (setq-local tar--compression compression)
        (setq-local tar-superior-buffer tar-buffer)
        (setq-local tar-superior-descriptor descriptor)
        (setq buffer-read-only read-only-p)
        (tar-subfile-mode 1)))
    (cond
     (view-p
      (view-buffer buffer (and just-created 'kill-buffer-if-not-modified)))
     ((eq other-window-p 'display) (display-buffer buffer))
     (other-window-p (switch-to-buffer-other-window buffer))
     (t (switch-to-buffer buffer)))))


(defun tar-extract-other-window ()
  "In Tar mode, find this entry of the tar file in another window."
  (interactive)
  (tar-extract t))

(defun tar-display-other-window ()
  "In Tar mode, display this entry of the tar file in another window."
  (interactive)
  (tar-extract 'display))

(defun tar-view ()
  "In Tar mode, view the tar file entry on this line."
  (interactive)
  (tar-extract 'view))


(defun tar-read-file-name (&optional prompt)
  "Read a file name with this line's entry as the default."
  (or prompt (setq prompt "Copy to: "))
  (let* ((default-file (expand-file-name
			(tar-header-name (tar-current-descriptor))))
	 (target (expand-file-name
		  (read-file-name prompt
				  (file-name-directory default-file)
				  default-file nil))))
    (if (or (string= "" (file-name-nondirectory target))
	    (file-directory-p target))
	(setq target (concat (if (string-match "/$" target)
				 (substring target 0 (1- (match-end 0)))
				 target)
			     "/"
			     (file-name-nondirectory default-file))))
    target))


(defun tar-copy (&optional to-file)
  "In Tar mode, extract this entry of the tar file into a file on disk.
If TO-FILE is not supplied, it is prompted for, defaulting to the name of
the current tar-entry.

If `tar-copy-preserve-time' is non-nil, the original
timestamp (if present in the tar file) will be used on the
extracted file."
  (interactive (list (tar-read-file-name)))
  (let* ((descriptor (tar-get-descriptor))
	 (name (tar-header-name descriptor))
	 (size (tar-header-size descriptor))
	 (date (tar-header-date descriptor))
	 (start (tar-header-data-start descriptor))
	 (end (+ start size))
	 (inhibit-file-name-handlers inhibit-file-name-handlers)
	 (inhibit-file-name-operation inhibit-file-name-operation))
    (with-current-buffer
	(if (tar-data-swapped-p) tar-data-buffer (current-buffer))
      ;; Inhibit compressing a subfile again if *both* name and
      ;; to-file are handled by jka-compr
      (if (and (eq (find-file-name-handler name 'write-region)
		   'jka-compr-handler)
	       (eq (find-file-name-handler to-file 'write-region)
		   'jka-compr-handler))
	  (setq inhibit-file-name-handlers
		(cons 'jka-compr-handler
		      (and (eq inhibit-file-name-operation 'write-region)
			   inhibit-file-name-handlers))
		inhibit-file-name-operation 'write-region))
      (let ((coding-system-for-write 'no-conversion))
	(write-region start end to-file nil nil nil t))
      (when (and tar-copy-preserve-time
                 date)
	(set-file-times to-file date 'nofollow)))
    (message "Copied tar entry %s to %s" name to-file)))

(defun tar-new-entry (filename &optional index)
  "Insert a new empty regular file before point or at INDEX."
  (interactive "*sFile name: ")
  (barf-if-buffer-read-only)
  (when (member filename '("" "././@LongLink")) (error "Invalid tar name"))
  (let* ((index (or index (tar-current-position)))
         (tail (and (> index 0) (nthcdr (1- index) tar-parse-info)))
         (pos (if tail (tar-header-data-end (car tail)) 1))
         (entry (tar-new-regular-file-header filename))
         (block (tar-header-serialize entry t))
         (line (tar-header-block-summarize entry))
         (inhibit-quit t)
         (inhibit-modification-hooks t))
    (unless (<= 0 index (length tar-parse-info)) (error "Invalid entry index"))
    (save-excursion
      (goto-char (point-min))
      (forward-line index)
      (atomic-change-group
        (insert line ?\n)
        (with-current-buffer tar-data-buffer
          (goto-char pos)
          (insert block)
          (setf (tar-header-data-start entry) (point-marker)))))
    (if tail (push entry (cdr tail)) (push entry tar-parse-info))
    index))

(defun tar-flag-deleted (p &optional unflag)
  "In Tar mode, mark this sub-file to be deleted from the tar file.
With a prefix argument, mark that many files."
  (interactive "p")
  (beginning-of-line)
  (dotimes (_ (abs p))
    (if (tar-current-descriptor unflag) ; barf if we're not on an entry-line.
	(progn
	  (delete-char 1)
	  (insert (if unflag " " "D"))))
    (forward-line (if (< p 0) -1 1)))
  (if (eobp) nil (forward-char 36)))

(defun tar-unflag (p)
  "In Tar mode, un-mark this sub-file if it is marked to be deleted.
With a prefix argument, un-mark that many files forward."
  (interactive "p")
  (tar-flag-deleted p t))

(defun tar-unflag-backwards (p)
  "In Tar mode, un-mark this sub-file if it is marked to be deleted.
With a prefix argument, un-mark that many files backward."
  (interactive "p")
  (tar-flag-deleted (- p) t))


(defun tar--entry-start (index)
  "Start of member INDEX including any GNU or pax extensions."
  (if (zerop index) 1 (tar-header-data-end (nth (1- index) tar-parse-info))))

(defun tar-expunge-internal ()
  "Expunge the tar-entry specified by the current line."
  (barf-if-buffer-read-only)
  ;; Start after the preceding member to include all GNU and pax headers.
  (let* ((descriptor (tar-current-descriptor))
         (start (tar--entry-start (tar-current-position)))
         (inhibit-quit t)
         (inhibit-modification-hooks t))
    (atomic-change-group
      (delete-region (line-beginning-position) (line-beginning-position 2))
      (with-current-buffer tar-data-buffer
        (delete-region start (tar-header-data-end descriptor))))
    (setq tar-parse-info (delq descriptor tar-parse-info))))

(defun tar-expunge (&optional noconfirm)
  "In Tar mode, delete all the archived files flagged for deletion.
This does not modify the disk image; you must save the tar file itself
for this to be permanent."
  (interactive)
  (if (or noconfirm
	  (y-or-n-p (romacs-icons-question 'delete "Expunge files marked for deletion? ")))
      (let ((n 0))
	(save-excursion
	  (goto-char (point-min))
	  (while (not (eobp))
	    (if (= (following-char) ?D)
		(progn (tar-expunge-internal)
		       (setq n (1+ n)))
		(forward-line 1)))
	  ;; after doing the deletions, add any padding that may be necessary.
	  (tar-pad-to-blocksize))
	(if (zerop n)
	    (message "Nothing to expunge.")
	    (message "%s files expunged.  Be sure to save this buffer." n)))))


(defun tar-clear-modification-flags ()
  "Remove the stars at the beginning of each line."
  (interactive)
  (save-excursion
    (goto-char (point-min))
    (while (not (eobp))
      (if (not (eq (following-char) ?\s))
	  (progn (delete-char 1) (insert " ")))
      (forward-line 1))))


(defun tar--read-id (kind id name)
  "Read an owner or group KIND, defaulting to ID or NAME."
  (if (or current-prefix-arg (not name))
      (read-number (format "New %s number: " kind) id)
    (read-string (format "New %s string: " kind) name)))

(defun tar--number (value)
  "Encode VALUE as an eight-byte tar field."
  (unless (and (integerp value) (<= 0 value #o7777777))
    (error "Invalid tar number: %s" value))
  (format "%07o\0" value))

(defun tar--name (name width)
  "Encode NAME losslessly in a field of WIDTH bytes."
  (let* ((coding (or tar-file-name-coding-system 'utf-8-unix))
         (bytes (encode-coding-string name coding)))
    (unless (and (< (length bytes) width) (not (string-match-p "[\0\n]" name))
                 (equal name (decode-coding-string bytes coding)))
      (error "Invalid or oversized tar field: %s" name))
    (concat bytes (make-string (- width (length bytes)) 0))))

(defun tar-chown-entry (new-uid)
  "Change this entry's owner to NEW-UID.  With prefix, use a number."
  (interactive (let ((h (tar-current-descriptor)))
                 (list (tar--read-id "UID" (tar-header-uid h) (tar-header-uname h)))))
  (let* ((h (tar-current-descriptor)) (next (copy-sequence h)))
    (tar--replace-entry
     h (list (if (stringp new-uid)
                 (cons tar-uname-offset (tar--name (setf (tar-header-uname next) new-uid) 32))
               (cons tar-uid-offset (tar--number (setf (tar-header-uid next) new-uid)))))
     :updated next)))

(defun tar-chgrp-entry (new-gid)
  "Change this entry's group to NEW-GID.  With prefix, use a number."
  (interactive (let ((h (tar-current-descriptor)))
                 (list (tar--read-id "GID" (tar-header-gid h) (tar-header-gname h)))))
  (let* ((h (tar-current-descriptor)) (next (copy-sequence h)))
    (tar--replace-entry
     h (list (if (stringp new-gid)
                 (cons tar-gname-offset (tar--name (setf (tar-header-gname next) new-gid) 32))
               (cons tar-gid-offset (tar--number (setf (tar-header-gid next) new-gid)))))
     :updated next)))

(defun tar--pax-set (records key value)
  "Set KEY to VALUE in pax RECORDS, preserving the other attributes."
  (let* ((path (concat " " key "=" (encode-coding-string value 'utf-8-unix) "\n"))
         (size (length path)) (n (1+ size)) (pos 0) kept)
    (while (< pos (length records))
      (unless (and (string-match "\\([0-9]+\\) \\([^=]+\\)=" records pos)
                   (= pos (match-beginning 0)))
        (error "Malformed pax record"))
      (let ((end (+ pos (string-to-number (match-string 1 records)))))
        (unless (and (<= (match-end 0) end (length records)) (= (aref records (1- end)) ?\n))
          (error "Invalid pax length"))
        (unless (equal (match-string 2 records) key)
          (push (substring records pos end) kept))
        (setq pos end)))
    (while (/= n (+ size (length (number-to-string n))))
      (setq n (+ size (length (number-to-string n)))))
    (concat (apply #'concat (nreverse kept)) (number-to-string n) path)))

(defun tar--seal (block)
  "Fill the checksum field of the private copy BLOCK and return the sum."
  (let ((sum (tar-header-block-checksum block)))
    (store-substring block tar-chk-offset (format "%06o\0 " sum))
    (unless (= sum (tar-parse-octal-integer block tar-chk-offset tar-linkp-offset))
      (error "Invalid tar checksum"))
    sum))

(defun tar--extension (start end key value &optional encoded)
  "Set KEY to VALUE in START..END.  ENCODED is a GNU name in bytes."
  (let* ((block (if (< start end) (buffer-substring-no-properties start (+ start 512))
                  (let ((h (tar-new-regular-file-header "././@LongLink")))
                    (setf (tar-header-magic h) "ustar  \0" (tar-header-link-type h) ?L)
                    (tar-header-serialize h t))))
         (size (tar-parse-octal-integer block tar-size-offset tar-time-offset)))
    (unless (and (or (= start end) (= end (+ start 512 (tar-roundup-512 size))))
                 (= (tar-header-block-checksum block)
                    (tar-parse-octal-integer block tar-chk-offset tar-linkp-offset)))
      (error "Cannot rewrite invalid or combined extended headers"))
    (let ((data (pcase (aref block tar-linkp-offset)
                  (?L (concat encoded "\0"))
                  (?x (tar--pax-set (buffer-substring (+ start 512) (+ start 512 size)) key value))
                  (_ (error "Unsupported extended header")))))
      (store-substring block tar-size-offset (format "%011o " (length data)))
      (tar--seal block)
      (concat block data (make-string (mod (- (length data)) 512) 0)))))

(defun tar-rename-entry (new-name)
  "Change this entry's name to NEW-NAME."
  (interactive (list (read-string "New name: " (tar-header-name (tar-current-descriptor)))))
  (let* ((h (tar-current-descriptor)) (next (copy-sequence h))
         (start (tar--entry-start (tar-current-position)))
         (end (- (tar-header-data-start h) 512))
         (encoded (encode-coding-string new-name tar-file-name-coding-system))
         (long (>= (length encoded) 100))
         (fields (list (cons 0 (tar--name (if long "LongName" new-name) 100))))
         extension)
    (when (or (member new-name '("" "././@LongLink")) (string-match-p "[\0\n]" new-name)
              (not (equal new-name (decode-coding-string encoded tar-file-name-coding-system))))
      (error "Invalid tar name"))
    (when (or long (< start end))
      (setq extension (with-current-buffer tar-data-buffer
                        (tar--extension start end "path" new-name encoded))))
    (when (equal (tar-header-magic h) "ustar\0")
      (push (cons tar-prefix-offset (make-string 155 0)) fields))
    (setf (tar-header-name next) new-name)
    (tar--replace-entry h fields :updated next :extension extension)))

(defun tar-chmod-entry (new-mode)
  "Change this entry's protection bits to NEW-MODE."
  (interactive (list (tar-parse-octal-integer-safe (read-string "New protection (octal): "))))
  (let* ((h (tar-current-descriptor)) (next (copy-sequence h)))
    (setf (tar-header-mode next) new-mode)
    (tar--replace-entry h (list (cons tar-mode-offset (tar--number new-mode))) :updated next)))

(defun tar--patch-header (descriptor fields)
  "Patch a copy of DESCRIPTOR's last header block with offset/value FIELDS."
  (let* ((end (marker-position (tar-header-data-start descriptor)))
         (block (buffer-substring-no-properties (- end 512) end)))
    (barf-if-buffer-read-only)
    (unless (and (not enable-multibyte-characters)
                 (eq (marker-buffer (tar-header-data-start descriptor)) (current-buffer))
                 (<= (tar-header-data-end descriptor) (point-max)))
      (error "Invalid tar member bounds"))
    (unless (= (tar-header-checksum descriptor) (tar-header-block-checksum block))
      (error "Invalid checksum for %s" (tar-header-name descriptor)))
    (dolist (field fields)
      (let* ((offset (car field))
             (value (encode-coding-string (cdr field) 'no-conversion))
             (width (cond ((= offset tar-name-offset) 100)
                          ((memq offset (list tar-size-offset tar-time-offset)) 12)
                          ((memq offset (list tar-uname-offset tar-gname-offset)) 32)
                          ((= offset tar-prefix-offset) 155)
                          (t 8))))
        (when (> (length value) width) (error "Tar field too long"))
        (store-substring block offset value)))
    (setf (tar-header-checksum descriptor) (tar--seal block))
    block))

(cl-defun tar--replace-entry (descriptor fields &key bytes updated extension)
  "Apply FIELDS, optional BYTES, UPDATED metadata and EXTENSION to DESCRIPTOR."
  (barf-if-buffer-read-only)
  (let* ((index (or (memq descriptor tar-parse-info) (error "Stale tar entry")))
         (next (or updated (copy-sequence descriptor)))
         (start (marker-position (tar-header-data-start descriptor)))
         (row (- (length tar-parse-info) (length index)))
         (header (- start 512))
         (date (and bytes tar-update-datestamp (time-convert nil 'integer)))
         (first (if (or extension date) (tar--entry-start row) header))
         (extension (or extension
                        (and date (< first header)
                             (with-current-buffer tar-data-buffer
                               (when (= (char-after (+ first tar-linkp-offset)) ?x)
                                 (tar--extension first header "mtime" (number-to-string date)))))))
         (begin (if extension first header))
         (end (if bytes (tar-header-data-end descriptor) start))
         (block (with-current-buffer tar-data-buffer
                  (when date (push (cons tar-time-offset (concat (tar-octal-time date) " ")) fields))
                  (tar--patch-header next fields)))
         (replacement (concat extension block bytes (make-string (mod (- (length bytes)) 512) 0))))
    (when bytes
      (unless (= (length bytes) (tar-parse-octal-integer block tar-size-offset tar-time-offset))
        (error "Invalid tar member size"))
      (setf (tar-header-size next) (length bytes))
      (when date (setf (tar-header-date next) date)))
    (tar--commit-entry row descriptor next begin end replacement extension)))

(defun tar--commit-entry (row descriptor next begin end replacement extension)
  "Replace BEGIN..END by REPLACEMENT and publish NEXT in DESCRIPTOR at ROW.
Keep the row reversible until the raw edit succeeds.
EXTENSION precedes the header."
  (let ((line (tar-header-block-summarize next))
        (inhibit-quit t)
        (inhibit-modification-hooks t))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (forward-line row)
        (atomic-change-group
          (replace-region-contents (1+ (point)) (line-end-position) (substring line 1) 0)
          (with-current-buffer tar-data-buffer
            (replace-region-contents begin end replacement 0)
            (when extension
              (setf (tar-header-header-start next)
                    (and (= ?L (aref extension tar-linkp-offset)) (copy-marker begin t))))
            (set-marker (tar-header-data-start descriptor) (+ begin (length extension) 512))))))
    (cl-replace descriptor next)))

(defun tar-alter-one-field (data-position new-data-string &optional descriptor)
  "Replace the field at DATA-POSITION in DESCRIPTOR with NEW-DATA-STRING."
  (tar--replace-entry (or descriptor (tar-current-descriptor))
                      (list (cons data-position new-data-string))))

(defun tar-octal-time (timeval)
  ;; Format a timestamp as 11 octal digits.
  (format "%011o" (time-convert timeval 'integer)))

(defun tar--encode-member ()
  "Encode the whole member, rejecting silent character substitution."
  (save-restriction
    (widen)
    (let* ((text (buffer-substring-no-properties (point-min) (point-max)))
           (coding buffer-file-coding-system)
           (bytes (encode-coding-string text coding)))
      (unless (and (not (multibyte-string-p bytes))
                   (equal text (decode-coding-string bytes coding)))
        (error "Tar member cannot be saved losslessly with %s" coding))
      bytes)))

(defun tar--member-bytes ()
  "Return this member as stored, including any compression it came with."
  (when (derived-mode-p 'archive-mode)
    (user-error "Cannot store an Archive mode listing in a tar member"))
  (let ((bytes (or (files--contents-bytes) (tar--encode-member)))
        (info tar--compression))
    (if (not info) bytes
      (let ((program (jka-compr-info-compress-program info))
            (coding-system-for-read 'no-conversion)
            (coding-system-for-write 'no-conversion)
            (default-directory temporary-file-directory))
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert bytes)
          (unless (and program
                       (eq 0 (apply #'call-process-region (point-min) (point-max)
                                    program t '(t nil) nil (jka-compr-info-compress-args info)))
                       (> (buffer-size) 0))
            (error "Cannot recompress tar member using %s" program))
          (buffer-string))))))

(defun tar-subfile-save-buffer ()
  "In tar subfile mode, save this buffer into its parent tar-file buffer.
This doesn't write anything to disk; you must save the parent tar-file buffer
to make your changes permanent."
  (interactive)
  (unless (buffer-live-p tar-superior-buffer)
    (error "The tar buffer no longer exists; can't save"))
  (barf-if-buffer-read-only)
  (let* ((tick (buffer-chars-modified-tick))
         (descriptor tar-superior-descriptor)
         (bytes (tar--member-bytes))
         (fields (list (cons tar-size-offset (format "%011o " (length bytes))))))
    (with-current-buffer tar-superior-buffer
      (tar--replace-entry descriptor fields :bytes bytes))
    (when (= tick (buffer-chars-modified-tick)) (set-buffer-modified-p nil))
    (message "Saved into tar-buffer `%s'.  Be sure to save that buffer!"
             (buffer-name tar-superior-buffer))
    (setq last-coding-system-used buffer-file-coding-system)
    t))

(defun tar--prepare-save ()
  "Align the data before handing the save to the file writer."
  (unless (and (tar-data-swapped-p) (eq files--contents-buffer tar-data-buffer))
    (error "Missing archive data"))
  (when (and buffer-file-name (jka-compr-get-compression-info buffer-file-name))
    (unless (eq (find-file-name-handler buffer-file-name 'write-region) 'jka-compr-handler)
      (error "Compression is disabled for %s" buffer-file-name))
    (setq-local jka-compr-really-do-compress t))
  (tar-pad-to-blocksize)
  ;; Only the current visit's write-file-functions choose the destination.
  nil)

(defun tar-pad-to-blocksize ()
  "Keep two zero blocks after the last member and align the archive."
  (let* ((last (car (last tar-parse-info)))
         (end (if last (tar-header-data-end last) 1)))
    (with-current-buffer tar-data-buffer
      (when (> end (point-max)) (error "Truncated tar archive"))
      (save-excursion
        (goto-char end)
        (skip-chars-forward "\0")
        (unless (eobp)
          (error "Cannot replace trailing data after the tar end marker (concatenated archives?)"))
        (when tar-anal-blocksize
          (let ((goal (+ end 1024 (mod (- 1 end 1024) (* 512 tar-anal-blocksize)))))
            (cond ((> goal (point)) (insert (make-string (- goal (point)) 0)))
                  ((< goal (point)) (delete-region goal (point))))))))))

(defun tar-write-region-annotate (start _end)
  "Select the raw buffer for legacy callers saving a whole archive."
  (when (and (null start) (tar-data-swapped-p)) (set-buffer tar-data-buffer))
  nil)

(provide 'tar-mode)

;;; tar-mode.el ends here
