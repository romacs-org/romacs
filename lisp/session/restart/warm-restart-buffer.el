;;; warm-restart-buffer.el --- Restore a buffer and wake its deferred modes  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Derived from warm-restart.el (a GNU Emacs package for the same hand-off
;; between two Emacs processes) by Thanos Apollo, version 0.4.1.

;;; Commentary:
;; Recreate one buffer from its record.  A buffer can recover its contents
;; before the packages that provide its modes have loaded.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'desktop)
(require 'warm-restart-image)
(require 'warm-restart-paths)
(require 'warm-restart-handler)
(require 'warm-restart-text)

(defvar vc-follow-symlinks)
(defvar recentf-inhibit-tracking)

(defvar warm-restart--defer nil
  "Non-nil while a record no window shows is restored: its buffer's modes
wait until it is shown (`warm-restart--wake').")

(defvar-local warm-restart--deferred nil
  "In a buffer restored unseen, (RECORD . FILE): RECORD's major mode and
its package's data wait for it to be shown; FILE non-nil when it visits a
file whose mode, local variables and `find-file-hook' wait too.")

(defvar warm-restart--deferred-buffers nil
  "Buffers restored unseen, oldest first.
Killed buffers and those woken on demand drop out at the front.")

(defvar warm-restart--deferred-tail nil
  "Last cons of `warm-restart--deferred-buffers', or nil when empty.")

(defvar warm-restart--cut-short nil
  "Buffers whose wake a quit ended.  Their record waits for the next time
one is shown or visited: at an idle moment what ran away once would run
away again, with no one there who asked for it, and at a save it would keep
the user from saving.")

(defvar warm-restart--wake-timer nil
  "The idle timer that gives the next unseen buffer its modes, or nil.")

(defvar warm-restart-lock-pending nil
  "Buffer-local, set: lock this buffer's file at its next edit though it is
modified.  A file is normally locked only at the first edit of an unmodified
buffer; a restored buffer is modified already, so a lock another editor held
at the restore would never be asked about.  lisp/vm/insdel.el locks while this
is local and removes it once `lock-file' returns; a refusal refuses the
edit and the next one asks again.  Permanent: a change of major mode
leaves the buffer modified, so it must keep the pending lock too.")
(put 'warm-restart-lock-pending 'permanent-local t)

(defvar-local warm-restart--transcript-of nil
  "The shell mode this buffer's restored transcript came from, or nil.")

(defvar warm-restart--made nil
  "The buffer the restore of the record under way took for it, once it has
it, when nobody else can have made it since the restore looked: not one a
package's handler made, nor one found after a wait.")

(defun warm-restart--follow-symlinks ()
  "`vc-follow-symlinks' for a buffer restored or woken with no one to ask:
`ask' follows nothing, so the buffer stays the file its image names."
  (let ((follow (bound-and-true-p vc-follow-symlinks)))
    (unless (eq follow 'ask) follow)))

;;;; Restoring a buffer

(defun warm-restart--set-mode (record &optional force)
  "Put the current buffer in RECORD's major mode (even when already active if
FORCE).  A file's is the one `normal-mode' gave it.  A shell's mode gives
`fundamental-mode' and marks it a transcript
\(`warm-restart--transcript-of') for images written before transcripts."
  (let ((mode (plist-get record :mode)))
    (cond ((warm-restart--shell-mode-p mode)
           (fundamental-mode)
           (setq warm-restart--transcript-of mode)
           (unless (warm-restart--transcript-name-p (buffer-name))
             (rename-buffer (warm-restart--transcript-name (buffer-name) #'get-buffer))))
          ((eq (plist-get record :strategy) 'file))
          ((or force (not (eq major-mode mode))) (funcall mode)))))

(defun warm-restart--with-known-mode (record)
  "RECORD, or, when this session defines no mode of its name, RECORD in
`fundamental-mode', which the report says: no library is loaded for it,
as the init may have dropped its package."
  (let ((mode (plist-get record :mode)))
    (if (fboundp mode)
        record
      (push (list :buffer (plist-get record :name) :reason (format "%s is not defined in this session; plain text" mode))
            warm-restart--problems)
      (plist-put (copy-sequence record) :mode 'fundamental-mode))))

(defun warm-restart--apply-package-state (record)
  "Give the current buffer the data of RECORD that is its package's: its
modes with a desktop handler, then its variables.  A restored transcript
takes none of its shell's, only a header naming it."
  (if warm-restart--transcript-of
      (setq-local header-line-format (warm-restart--transcript-header warm-restart--transcript-of))
    (let ((locals (warm-restart--package-locals (plist-get record :locals))))
      ;; An older image lists every minor mode of every buffer.
      (when (assq 'desktop-locals-to-save locals)
        (dolist (mode (plist-get record :minor-modes))
          (desktop-load-file mode)
          (when-let* ((handler (cdr (assq mode desktop-minor-mode-handlers))))
            (with-demoted-errors "warm-restart: %S" (funcall handler locals)))))
      (pcase-dolist (`(,var . ,value) locals) (set (make-local-variable var) value)))))

(defun warm-restart--recorded-coding (record)
  "(:coding CODING ...) of RECORD, or nil when it has none.
An older image has it among the locals, but for a file's."
  (or (plist-member record :coding)
      (when-let* ((local (assq 'buffer-file-coding-system (plist-get record :locals))))
        (list :coding (cdr local)))))

(defun warm-restart--put-coding (record)
  "Give the current buffer RECORD's coding system, what a save writes with."
  (let* ((recorded (warm-restart--recorded-coding record)) (coding (cadr recorded)))
    (when (and recorded (coding-system-p coding))
      (setq buffer-file-coding-system coding))))

(defun warm-restart--coding-to-visit-with (record literal)
  "The coding system to read RECORD's file with, or nil for it to decide.
It is the one the user asked for.  An older image says only which one was
used, so a LITERAL visit, or one the file decides, is left out."
  (if (plist-member record :coding-explicit)
      (let ((asked (car (plist-get record :coding-explicit)))) (and (coding-system-p asked) asked))
    (and (not literal) (romacs-revert-recorded-coding (cadr (warm-restart--recorded-coding record))))))

(defun warm-restart--visit-file (record literal final)
  "Return the buffer visiting RECORD's file, LITERAL or not.
FINAL says its text is final, so that modes need not wait for it."
  (let* ((file (plist-get record :file)) (before (buffer-list))
         (coding-system-for-read (warm-restart--coding-to-visit-with record literal))
         (buffer (if final
                     (find-file-noselect file t)
                   ;; Unseen, literal, transcript, or carried text: modes wait for final text.
                   (let ((auto-mode-alist nil) (magic-mode-alist nil) (magic-fallback-mode-alist nil)
                         (interpreter-mode-alist nil) (enable-local-variables nil) (find-file-hook nil))
                     (find-file-noselect file t literal)))))
    (unless (memq buffer before)
      (unless (file-remote-p file) (setq warm-restart--made buffer))
      (when (plist-member record :coding-explicit)
        ;; (READ . WRITE), a copy, as `set-buffer-file-coding-system' changes it.
        (let ((explicit (plist-get record :coding-explicit)))
          (with-current-buffer buffer
            (setq buffer-file-coding-system-explicit
                  (and explicit (cons (car explicit) (cdr explicit))))))))
    buffer))

(defun warm-restart--apply-common (record)
  "Apply RECORD's positions, directory and read-only flag."
  (let ((clamp (lambda (n) (and n (max (point-min) (min n (1+ (buffer-size))))))))
    (widen)
    (setq default-directory (plist-get record :directory))
    (when-let* ((mark (funcall clamp (plist-get record :mark)))) (set-marker (mark-marker) mark))
    (setq mark-ring (mapcar (lambda (n) (copy-marker (funcall clamp n))) (plist-get record :mark-ring)))
    (when (plist-get record :mark-active) (setq mark-active t))
    (goto-char (funcall clamp (plist-get record :point)))
    (when-let* ((narrowing (plist-get record :narrowing)))
      (narrow-to-region (funcall clamp (car narrowing)) (funcall clamp (cdr narrowing))))
    (setq buffer-read-only (plist-get record :read-only))))

(defun warm-restart--initialize-modes (record text file-mode)
  "Initialize RECORD's modes on TEXT, visiting in FILE-MODE first when requested."
  (if warm-restart--defer
      (warm-restart--defer-modes record file-mode)
    (let ((buffer (current-buffer)) (force (eq (plist-get record :strategy) 'text)))
      (warm-restart--preserve-edits
       text (plist-get record :properties)
       (lambda ()
         (when (and text file-mode)
           (save-current-buffer (normal-mode t) (run-hooks 'find-file-hook)))
         (when (buffer-live-p buffer)
           (let ((inhibit-read-only (or force inhibit-read-only)))
             (warm-restart--set-mode record force))
           (warm-restart--apply-package-state record))))
      (unless (buffer-live-p buffer) (error "Buffer killed while restoring its modes")))))

(declare-function romacs-checkpoint--local-p "romacs-checkpoint-write" (file))
(declare-function romacs-checkpoint--unsaved-record-p "romacs-checkpoint" (record))
(declare-function romacs-checkpoint--disk-state "romacs-checkpoint" (file))
(declare-function romacs-checkpoint--unchanged-p "romacs-checkpoint" (disk-state record))

(defun warm-restart--replaced-p (record)
  "Non-nil when RECORD's local file is not the one its buffer read, though
its time may be the same (`romacs-checkpoint--unchanged-p'), or is
missing, as another may come to take its place.  Its buffer then takes
the time of no file, so saving asks and no checkpoint takes the file on
disk for the one read.  An older image's record does not say."
  (when-let* ((file (plist-get record :file))
              ((plist-member record :disk-meta))
              ((romacs-checkpoint--local-p file)))
    (let ((state (romacs-checkpoint--disk-state file)))
      (not (and state (romacs-checkpoint--unchanged-p state record))))))

(defun warm-restart--restore-modtime (record)
  "Keep RECORD's protection against saving over a newer file."
  (let ((changed (warm-restart--replaced-p record)))
    (when (and changed (plist-get record :file-view))
      (warm-restart--buffer-problem "Archive changed on disk. Check it before saving your edits."))
    (ignore-errors (set-visited-file-modtime (if changed -1 (plist-get record :modtime))))))

(defun warm-restart--restore-file (record blobs)
  "Visit RECORD's file, put its carried text back, and return the buffer,
known as made here (`warm-restart--made') unless it was there before or a
remote host was waited for.  A buffer that visits no file, a directory's
that has taken the file's place, is not changed: an error.
One with carried text keeps the old modtime, so saving over a file changed
on disk still asks.  A clean file's text lives on disk, or in a buffer
still visiting it: with neither, it is reported, not restored empty."
  (unless (or (plist-get record :blob) (file-exists-p (plist-get record :file))
              (get-file-buffer (plist-get record :file)))
    (error "%s no longer exists" (plist-get record :file)))
  (let* ((enable-local-variables :safe) (large-file-warning-threshold nil)
         (text (warm-restart--carried-text record blobs))
         ;; Older images only have the mode to distinguish a literal visit.
         (literal (if (plist-member record :literal) (plist-get record :literal)
                    (and (plist-get record :unibyte) (eq (plist-get record :mode) 'fundamental-mode))))
         (file-mode (not (or literal (plist-get record :transcript-of))))
         (buffer (warm-restart--visit-file record literal (and (not warm-restart--defer) (not text) file-mode))))
    (unless (buffer-local-value 'buffer-file-name buffer)
      (error "%s is no file now: %s" (plist-get record :file) (buffer-local-value 'major-mode buffer)))
    (with-current-buffer buffer
      ;; The visit settled what a clean file is now; only carried text
      ;; needs the coding system it had.
      (when text (warm-restart--put-coding record))
      (when (and warm-restart--defer (plist-get record :file-view) (not text))
        (set-buffer-multibyte nil))
      (when text
        (warm-restart--put-text text (plist-get record :unibyte))
        (set-buffer-modified-p (plist-get record :modified))
        (warm-restart--restore-modtime record)
        (when (plist-get record :modified) (setq-local warm-restart-lock-pending t)))
      (warm-restart--put-properties (plist-get record :properties))
      (warm-restart--initialize-modes record text file-mode)
      (when text (set-buffer-modified-p (plist-get record :modified)))
      (warm-restart--apply-common record)
      (when (and (warm-restart--put-undo record) (plist-get record :undo))
        (push (list :buffer (plist-get record :name) :reason "file changed on disk; reopened, undo dropped")
              warm-restart--problems))
      (unless (or (equal (buffer-name) (plist-get record :name)) (plist-get record :uniquify))
        (rename-buffer (plist-get record :name) t)))
    buffer))

(defun warm-restart--restore-text (record blobs)
  "Recreate RECORD's buffer from its carried text and return it."
  (with-current-buffer (setq warm-restart--made (get-buffer-create (plist-get record :name)))
    (setq default-directory (plist-get record :directory))
    (warm-restart--put-coding record)
    (let ((text (warm-restart--carried-text record blobs))
          (record (warm-restart--with-known-mode record)))
      (warm-restart--put-text text (plist-get record :unibyte))
      (warm-restart--put-properties (plist-get record :properties))
      (warm-restart--initialize-modes record text nil))
    (set-buffer-modified-p (plist-get record :modified))
    (warm-restart--apply-common record)
    (when (plist-get record :member)
      (warm-restart--offer-member)
      (when (buffer-modified-p)
        (warm-restart--buffer-problem header-line-format)))
    (warm-restart--put-undo record)
    (current-buffer)))

(defun warm-restart--restore-indirect (record buffers)
  "Recreate RECORD's indirect buffer of its restored base in BUFFERS."
  (let ((base (gethash (plist-get record :base) buffers)))
    (unless (buffer-live-p base) (error "Its base buffer was not restored"))
    (with-current-buffer (setq warm-restart--made
                               (make-indirect-buffer base (generate-new-buffer-name (plist-get record :name)) nil t))
      (let ((inhibit-read-only t) (inhibit-modification-hooks t))
        (warm-restart--initialize-modes (warm-restart--with-known-mode record) nil nil))
      (warm-restart--put-coding record)
      (warm-restart--apply-common record)
      (current-buffer))))

(defun warm-restart--restore-handler (record buffers)
  "Recreate RECORD through its desktop handler, recording declines in BUFFERS."
  ;; An autoload counts as not loaded: its library may register the handler.
  (desktop-load-file (plist-get record :mode))
  (when-let* ((result (warm-restart--call-desktop-handler record (warm-restart--directory) buffers)))
    (with-current-buffer result
      (unless (equal (buffer-name) (plist-get record :name)) (rename-buffer (plist-get record :name) t))
      (warm-restart--apply-package-state record)
      (warm-restart--put-coding record)
      (when-let* ((point (plist-get record :point))) (goto-char (min point (point-max))))
      (setq buffer-read-only (plist-get record :read-only)))
    result))

(defun warm-restart--rescued-text (record blobs condition)
  "What a rescue buffer of RECORD holds after CONDITION: its carried text,
or its handler's saved data printed, or nil."
  (or (warm-restart--carried-text record blobs)
      (and (plist-get record :misc)
           (format ";; %s could not restore this buffer: %s\n;; What it saved:\n%s\n"
                   (plist-get record :mode) (error-message-string condition)
                   (let ((print-length nil) (print-level nil)) (pp-to-string (plist-get record :misc)))))))

(defun warm-restart--rescue (record blobs condition)
  "After CONDITION, put RECORD's carried text, or its handler's saved data,
in a new fundamental-mode buffer so it is never lost; return that buffer,
or nil when there is neither."
  (when-let* ((text (warm-restart--rescued-text record blobs condition)))
    (with-current-buffer (generate-new-buffer (plist-get record :name))
      (warm-restart--put-text text (plist-get record :unibyte))
      (warm-restart--take-id (plist-get record :id))
      ;; What a view had unsaved is only printed in it (`warm-restart--prove').
      (unless (plist-get record :unsaved) (warm-restart--hold record))
      (when (and (plist-get record :file) (plist-get record :blob))
        (setq buffer-file-name (plist-get record :file))
        (set-visited-file-modtime (if (warm-restart--replaced-p record) -1 (plist-get record :modtime))))
      (when (plist-get record :member) (warm-restart--offer-member))
      (set-buffer-modified-p t)
      (setq default-directory (plist-get record :directory))
      (push (list :buffer (plist-get record :name) :text t
                  :reason (format "restored as plain text: %s" (error-message-string condition)))
            warm-restart--problems)
      (current-buffer))))

(defun warm-restart--made-buffer (record)
  "The live buffer RECORD's text goes in: its file's, or a text's namesake.
Another file's buffer of that name is none."
  (pcase (plist-get record :strategy)
    ('file (find-buffer-visiting (plist-get record :file)))
    ('text (get-buffer (plist-get record :name)))))

(defun warm-restart--not-for-text (record buffer)
  "What BUFFER is here that RECORD's text must not replace, or nil: saving
one that visits a file would write the text over it, and a view of another
mode, a directory's listing say, is somebody's, as is a text two buffers share."
  (cond ((romacs-checkpoint--visited-file buffer) "visits a file")
        ((or (buffer-base-buffer buffer) (cl-find buffer (buffer-list) :key #'buffer-base-buffer))
         "shares its text with another buffer")
        ((and (buffer-local-value 'buffer-read-only buffer)
              (not (eq (buffer-local-value 'major-mode buffer) (plist-get record :mode))))
         (format "is a %s view" (buffer-local-value 'major-mode buffer)))))

(defun warm-restart--beside-namesake (record)
  "RECORD, or, for a text whose namesake is not for it here
\=(`warm-restart--not-for-text'), RECORD under a name of its own."
  (let* ((name (plist-get record :name))
         (namesake (and (eq (plist-get record :strategy) 'text) (get-buffer name)))
         (what (and namesake (warm-restart--not-for-text record namesake))))
    (if (not what)
        record
      (let ((free (generate-new-buffer-name (format "%s (restored)" name))))
        (push (list :buffer name :reason (format "%s %s here; the carried text is in %s" name what free))
              warm-restart--problems)
        (plist-put (copy-sequence record) :name free)))))

(defun warm-restart--discard (buffer)
  "Kill BUFFER, half made by a failed restore, without asking."
  (with-current-buffer buffer (set-buffer-modified-p nil))
  (let ((kill-buffer-query-functions nil) (kill-buffer-hook nil)) (kill-buffer buffer)))

(defun warm-restart--put-copy (record text &optional header)
  "Put RECORD's TEXT in the current non-visiting buffer with HEADER.
Keep a file's coding if it can still write the copy without loss."
  (warm-restart--put-text text (plist-get record :unibyte))
  (when (eq (plist-get record :strategy) 'file)
    (warm-restart--put-coding record)
    (when-let* ((coding buffer-file-coding-system))
      (cond ((not enable-multibyte-characters)
             (unless (plist-get (coding-system-plist coding) :ascii-compatible-p)
               (setq buffer-file-coding-system 'raw-text-unix)))
            ((unencodable-char-position (point-min) (point-max) coding)
             (setq buffer-file-coding-system (coding-system-change-text-conversion coding 'utf-8))))))
  (setq default-directory (or (plist-get record :directory) default-directory))
  (if (plist-get record :member)
      (warm-restart--offer-member)
    (when header (setq-local header-line-format header))
    (setq-local buffer-offer-save t))
  (warm-restart--take-id (plist-get record :id))
  (warm-restart--hold record)
  (set-buffer-modified-p t))

(defun warm-restart--beside (record blobs why &optional show)
  "Return a new buffer with RECORD's text from BLOBS, reporting WHY.
With SHOW, display WHY in the buffer header too."
  (with-current-buffer (generate-new-buffer (format "%s (restored)" (plist-get record :name)))
    (warm-restart--put-copy record (or (plist-get record :unsaved) (warm-restart--carried-text record blobs))
                            (and show (propertize why 'face 'warning)))
    (push (list :buffer (plist-get record :name) :reason (format "%s; the carried text is in %s" why (buffer-name)))
          warm-restart--problems)
    (current-buffer)))

(defun warm-restart--prove (record blobs buffer why)
  "Note that BUFFER, which RECORD came back as if any did, holds the text
RECORD carries; when it does not, put that beside it, as WHY says.  Of an
older image's view nobody can tell (`warm-restart--unproven-p')."
  (cond ((null (warm-restart--text-of record)))
        ((and (buffer-live-p buffer) (with-current-buffer buffer (warm-restart--holds-p record)))
         (with-current-buffer buffer
           (warm-restart--hold record)
           (when (and (plist-get record :blob) (plist-get record :modified)) (set-buffer-modified-p t))))
        ((warm-restart--unproven-p record))
        (t (warm-restart--beside record blobs why))))

;;;; Transcripts in older images

(defun warm-restart--prepare (form)
  "FORM's records, ready to restore.  An unedited file's record carries its
text only when the file was gone, which made it the one copy left: its
buffer comes back modified, whatever took the file's place since, so a
checkpoint holds it and saving asks.  One whose text is kept elsewhere
comes back as it was (`romacs-checkpoint--unsaved-record-p').  In an image
written before shells were carried as transcripts (no `:transcripts') a
record may name a shell's mode: it carries `:legacy-names', a table of all
the image's, for `warm-restart--legacy-destination' to name its buffer from
at its turn."
  (let ((records (mapcar (lambda (record)
                           (if (and (eq (plist-get record :strategy) 'file) (romacs-checkpoint--unsaved-record-p record))
                               (plist-put (copy-sequence record) :modified t)
                             record))
                         (plist-get form :buffers))))
    (if (plist-get form :transcripts)
        records
      (let ((names (make-hash-table :test #'equal)))
        (dolist (record records) (puthash (plist-get record :name) t names))
        (mapcar (lambda (record)
                  (if (memq (plist-get record :strategy) '(file text indirect))
                      (plist-put (copy-sequence record) :legacy-names names)
                    record))
                records)))))

(defun warm-restart--legacy-destination (record)
  "RECORD, or, for a record of an older image (`:legacy-names') whose mode
is a shell's, the record under its transcript's name, which no record of
the image nor a live buffer has: its buffer is made under that name, so
it never lands in a live shell nor waits unseen under the shell's name.
A mode not loaded yet is loaded here with each parent not loaded yet, at
the record's own turn and within its passive restore, to know it; one
that cannot be resolved so is taken for a shell's.  Either way the record
is its transcript's (`warm-restart--inert-record'): nothing retries the
mode."
  (let ((names (plist-get record :legacy-names)) (mode (plist-get record :mode)))
    (if (not (and names mode (symbolp mode)))
        record
      (let ((inert (or (memq mode warm-restart--shell-modes)
                       (not (condition-case nil (warm-restart--mode-resolved-p mode) (error nil)))
                       (warm-restart--shell-mode-p mode))))
        (if (not inert)
            record
          (let ((name (warm-restart--transcript-name (plist-get record :name)
                                                     (lambda (n) (or (gethash n names) (get-buffer n))))))
            (puthash name t names)
            (plist-put (warm-restart--inert-record record mode) :name name)))))))

(defun warm-restart--inert-record (record mode)
  "RECORD as the record of a transcript of a MODE buffer: `fundamental-mode',
no uniquify, its locals only the header naming MODE, `:transcript-of' MODE."
  (let ((record (copy-sequence record)))
    (dolist (pair `((:mode . fundamental-mode) (:transcript-of . ,mode) (:uniquify . nil)
                    (:locals . ((header-line-format . ,(warm-restart--transcript-header mode))))))
      (setq record (plist-put record (car pair) (cdr pair))))
    record))

(defun warm-restart--mode-resolved-p (mode)
  "Load MODE and each of its parents not loaded yet, through the libraries
their autoloads name, an alias's target included; non-nil when MODE and
every parent are then defined.  May signal, as a load may."
  (let ((each mode) (resolved t) (seen nil))
    (while (and resolved each (not (memq each seen)))
      (push each seen)
      (when (and (fboundp each) (autoloadp (symbol-function each)))
        (autoload-do-load (symbol-function each) each))
      (let ((definition (and (fboundp each) (symbol-function each))))
        (cond ((and definition (symbolp definition)) (setq each definition)) ; an alias: its target
              ((and definition (not (autoloadp definition))) (setq each (get each 'derived-mode-parent)))
              (t (setq resolved nil)))))
    resolved))

;;;; Restoring one record

(defun warm-restart--remake (record blobs buffers existing)
  "The buffer RECORD's strategy makes, or EXISTING, which it would reuse;
when it fails, a buffer known to be the attempt's (`warm-restart--made') is
replaced by the rescue; any other stays."
  (condition-case condition
      (let ((buffer (pcase (plist-get record :strategy)
                      ('file (warm-restart--restore-file record blobs))
                      ('text (warm-restart--restore-text record blobs))
                      ('indirect (warm-restart--restore-indirect record buffers))
                      ('handler (warm-restart--restore-handler record buffers)))))
        (when buffer
          (with-current-buffer buffer
            (setq warm-restart--held nil) ; what it had before is no more
            (warm-restart--take-id (plist-get record :id))))
        buffer)
    (error (when (and (buffer-live-p warm-restart--made) (not (eq warm-restart--made existing)))
             (warm-restart--discard warm-restart--made))
           (or (warm-restart--rescue record blobs condition)
               (progn (push (list :buffer (plist-get record :name) :reason (error-message-string condition))
                            warm-restart--problems)
                      nil)))))

(defun warm-restart--restore-buffer (record blobs buffers)
  "Restore RECORD; record its buffer under its id in BUFFERS, and prove its
text is here (`warm-restart--prove').  A buffer it would reuse that was
edited here first keeps its edits, and one not for a text is left as it is
\(`warm-restart--beside-namesake')."
  (let* ((record (warm-restart--beside-namesake (warm-restart--legacy-destination record)))
         (existing (warm-restart--made-buffer record))
         (warm-restart--made nil)
         ;; One made here meanwhile keeps the modes it has, and a modified
         ;; file, which a save may write, has its own at once: no deferral.
         (warm-restart--defer (and warm-restart--defer (not (buffer-live-p existing))
                                   (not (and (eq (plist-get record :strategy) 'file) (plist-get record :modified)))))
         (edited (and (buffer-live-p existing) (buffer-modified-p existing)))
         (buffer (if edited existing (warm-restart--remake record blobs buffers existing))))
    (when buffer
      (puthash (plist-get record :id) buffer buffers)
      ;; Shown already (a window took its name meanwhile): its modes now.
      (when (get-buffer-window buffer t) (warm-restart--wake buffer)))
    ;; One edited here is another's, though it may read the same.
    (warm-restart--prove record blobs (and (or (not edited) (warm-restart--has-id-p (plist-get record :id) existing)) buffer)
                         (if edited (format "edited in %s before its turn in the restore, which kept the edits" (buffer-name existing))
                           "it did not come back as it was"))))

(defun warm-restart--restore-one (record blobs buffers)
  "Restore RECORD with BLOBS into BUFFERS: passively, locking nothing, and
asking nothing, since no one may be there to answer (a prompt signals,
and the buffer is rescued as text).  A file brought back is not one just
opened: recentf's list stays.  Its problems."
  (let ((recentf-inhibit-tracking t)
        (warm-restart-passive t) (create-lockfiles nil) (inhibit-interaction t)
        (vc-follow-symlinks (warm-restart--follow-symlinks)) (warm-restart--problems nil))
    ;; Whatever fails in one record, the next ones are restored.
    (condition-case err
        (if-let* ((warning (warm-restart--archive-warning record blobs)))
            (puthash (plist-get record :id) (warm-restart--beside record blobs warning t) buffers)
          (warm-restart--restore-buffer record blobs buffers))
      (error (push (list :buffer (plist-get record :name) :reason (format "not restored: %s" (error-message-string err)))
                   warm-restart--problems)))
    warm-restart--problems))

;;;; Deferred mode setup

(defun warm-restart--defer-modes (record file)
  "Let the current buffer's modes wait for it to be shown: RECORD's, and
FILE's own first when it visits one (`warm-restart--deferred')."
  (setq warm-restart--deferred (cons record file))
  (let ((tail warm-restart--deferred-tail))
    (setq warm-restart--deferred-tail (list (current-buffer)))
    (if tail
        (setcdr tail warm-restart--deferred-tail)
      (setq warm-restart--deferred-buffers warm-restart--deferred-tail)
      (add-hook 'window-buffer-change-functions #'warm-restart--wake-shown)
      (add-hook 'before-save-hook #'warm-restart--wake-current)
      ;; Code that reads a file's buffer (an agenda) finds it through this.
      (advice-add 'find-file-noselect :filter-return #'warm-restart--wake-found))))

(defun warm-restart--trim-deferred ()
  "Discard finished entries up to the oldest buffer still waiting."
  (while (when-let* ((buffer (car warm-restart--deferred-buffers)))
           (or (not (buffer-live-p buffer))
               (memq buffer warm-restart--cut-short)
               (not (buffer-local-value 'warm-restart--deferred buffer))))
    (pop warm-restart--deferred-buffers))
  (setq warm-restart--cut-short (cl-delete-if-not #'buffer-live-p warm-restart--cut-short))
  (unless warm-restart--deferred-buffers (setq warm-restart--deferred-tail nil))
  (unless (or warm-restart--deferred-buffers warm-restart--cut-short)
    (remove-hook 'window-buffer-change-functions #'warm-restart--wake-shown)
    (remove-hook 'before-save-hook #'warm-restart--wake-current)
    (advice-remove 'find-file-noselect #'warm-restart--wake-found)))

(defun warm-restart--wake (buffer)
  "Give BUFFER, restored unseen, the modes its record names: its file's
mode, local variables and `find-file-hook' when it visits one, else the
record's major mode, then its package's data.
It asks nothing, as it often runs on an idle timer with no one to answer:
a question signals, and a link into version control stays the file its
image names unless `vc-follow-symlinks' says to follow.  A quit is passed
on, and leaves the rest to another wake (`warm-restart--cut-short')."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when-let* ((deferred warm-restart--deferred))
        (setq warm-restart--deferred nil
              warm-restart--cut-short (delq buffer warm-restart--cut-short))
        (condition-case err (warm-restart--run-deferred buffer deferred)
          (quit
           (when (buffer-live-p buffer)
             (with-current-buffer buffer (setq warm-restart--deferred deferred))
             (push buffer warm-restart--cut-short)
             ;; The C-g that waits as a key says "Quit" first.
             (run-with-timer 0 nil #'warm-restart--say-cut-short buffer))
           (warm-restart--trim-deferred)
           (signal (car err) (cdr err)))))))
  (when (or warm-restart--deferred-buffers warm-restart--cut-short) (warm-restart--trim-deferred)))

(defun warm-restart--say-cut-short (buffer)
  "Say that BUFFER still lacks its modes, and what gives them to it."
  (when (and (buffer-live-p buffer) (memq buffer warm-restart--cut-short))
    (message (substitute-command-keys
              (if (buffer-file-name buffer) "C-g left `%s' without its modes; \\[find-file] it again to set them up"
                "C-g left `%s' without its modes; switch away and back to set them up"))
             (buffer-name buffer))))

(defun warm-restart--run-deferred (buffer deferred)
  "Run what DEFERRED (`warm-restart--deferred') names in BUFFER, the current
one.  Its text, once the user or the image changed it, and whether it is
modified stay, however that ends."
  (let ((record (car deferred)) (modified (buffer-modified-p)) (inhibit-read-only t)
        (inhibit-interaction t) (vc-follow-symlinks (warm-restart--follow-symlinks))
        (recentf-inhibit-tracking t))
    (unwind-protect
        (warm-restart--preserve-edits
         (and (or modified (plist-get record :blob)) (save-restriction (widen) (buffer-string))) nil
         (lambda ()
           (when (cdr deferred)
             (warm-restart--on-whole-text buffer (lambda ()
                                                   (let ((enable-local-variables :safe)) (normal-mode t))
                                                   (run-hooks 'find-file-hook))))
           (warm-restart--on-whole-text buffer (lambda ()
                                                 (warm-restart--set-mode record)
                                                 (warm-restart--apply-package-state record)
                                                 (when (and (plist-get record :member) (not buffer-file-name))
                                                   (warm-restart--offer-member))))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p modified))))))

(defun warm-restart--on-whole-text (buffer function)
  "Call FUNCTION in BUFFER, when it is live, on its whole text, as at a
visit, its errors demoted; its point and narrowing stay."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (save-excursion
        (save-restriction
          (widen)
          (with-demoted-errors "warm-restart: %S" (funcall function)))))))

(defun warm-restart--wake-found (buffer)
  "BUFFER, which `find-file-noselect' found, woken first."
  (warm-restart--wake buffer)
  buffer)

(defun warm-restart--wake-shown (frame)
  "Wake each buffer FRAME's windows show (`window-buffer-change-functions').
One whose wake a quit ended is woken only by a window that did not show it
before.  A quit leaves with this off its hook until the display is done, or
the display would set it aside (`romacs--set-aside') and not call it again."
  (condition-case err
      (dolist (window (window-list frame 'never))
        (let ((buffer (window-buffer window)))
          (unless (and (memq buffer warm-restart--cut-short) (eq buffer (window-old-buffer window)))
            (warm-restart--wake buffer))))
    (quit
     (remove-hook 'window-buffer-change-functions #'warm-restart--wake-shown)
     (run-with-timer 0 nil #'warm-restart--watch-shown)
     (signal (car err) (cdr err)))))

(defun warm-restart--watch-shown ()
  "Have the display wake what it shows, while a buffer waits for that."
  (when (or warm-restart--deferred-buffers warm-restart--cut-short)
    (add-hook 'window-buffer-change-functions #'warm-restart--wake-shown)))

(defun warm-restart--wake-current ()
  "Wake the buffer about to be saved (`before-save-hook'), unless a quit
ended its wake: it can be saved without its modes."
  (unless (memq (current-buffer) warm-restart--cut-short)
    (warm-restart--wake (current-buffer))))

(defun warm-restart--wake-soon ()
  "Wake the unseen buffers when the editor is idle, the oldest first, one
an idle moment, while no key waits: code that reads a buffer unshown (an
agenda reading its files) finds its mode soon."
  (when (and warm-restart--deferred-buffers (not warm-restart--wake-timer))
    (setq warm-restart--wake-timer
          (run-with-idle-timer (+ (if-let* ((idle (current-idle-time))) (float-time idle) 0) 0.5) nil
                               #'warm-restart--wake-idle))))

(defun warm-restart--wake-idle ()
  (setq warm-restart--wake-timer nil)
  (when-let* ((buffer (car warm-restart--deferred-buffers)))
    (unwind-protect (unless (input-pending-p) (warm-restart--wake buffer))
      (warm-restart--wake-soon))))

(provide 'warm-restart-buffer)
;;; warm-restart-buffer.el ends here
