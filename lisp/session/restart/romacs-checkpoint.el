;;; romacs-checkpoint.el --- Idle checkpoints of unsaved buffers, recovered after a crash  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-checkpoint-mode' checkpoints the buffers holding unsaved text
;; while the session is idle (romacs-checkpoint-write.el), in place of
;; auto-save files.
;;
;; A checkpoint whose process is gone is stale: it crashed, was killed,
;; or ran before a reboot.  A process is told from a
;; later one with its pid by its start time, and a reboot by the boot id;
;; another host's checkpoint, on a shared disk, is never touched, nor is a
;; live session's.  Recovery claims a stale checkpoint by renaming it, so
;; two starting sessions never both recover it, and a claim whose claimer
;; died is stale in turn; a directory or file that is not this user's
;; private one is never read.  Each buffer comes back modified, with its undo,
;; point and mode, through warm restart's restore; a file changed on disk
;; since its checkpoint comes back beside it, as "NAME (recovered)"
;; visiting no file, and its file is never written.  The claim is deleted
;; once this session's own checkpoint holds what it recovered; one that
;; cannot be read, whose text did not all come back, or whose edits no
;; checkpoint of this session's holds yet, stays, and a warning names it.
;;
;; A planned restart's image is claimed the same way by the session
;; restoring it (warm-restart-restore.el), so one that dies before its own
;; checkpoint holds the text leaves a stale claim.  Only its unsaved text
;; is recovered here.  Stale files are read newest first, and a buffer a
;; newer one brought back is not brought back again from an older.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-checkpoint-write)
(require 'warm-restart-paths)
(require 'warm-restart-text)

(declare-function warm-restart--buffer-id "warm-restart-image" ())
(declare-function warm-restart--read "warm-restart-image" (file))
(declare-function warm-restart--ordered "warm-restart-image" (records))
(declare-function warm-restart--restore-one "warm-restart-buffer" (record blobs buffers))
(declare-function warm-restart--rescued-text "warm-restart-buffer" (record blobs condition))
(declare-function warm-restart--take-id "warm-restart-image" (id))
(declare-function timer--function "timer" (timer))
(defvar warm-restart-last-report)
(defvar romacs-server-name)

(defvar romacs-checkpoint--inhibit-recovery nil
  "Non-nil when a planned restart's image is being restored here: the
session it carries is not a crash's, and no checkpoint is recovered at start.")

(defvar romacs-checkpoint--checked nil
  "The pid of the session that looked for stale checkpoints at its start.")

(defvar romacs-checkpoint--recovered nil
  "Hash table of the buffer ids a recovery under way has brought back.")

(defvar romacs-checkpoint-last-report nil
  "The results of the last recovery, one plist per checkpoint.")

;;;; Whose checkpoint

(defun romacs-checkpoint--owner-status (meta self-pid self-boot-id self-host proc-info)
  "Whether checkpoint META's process is `self', `live', `dead' or `foreign'.
SELF-PID, SELF-BOOT-ID and SELF-HOST are this session's; PROC-INFO is
\(:alive FLAG :zombie FLAG :proc-start TICKS) of META's pid here.  Another
host's checkpoint is foreign; one from before a reboot, or whose process
is gone, a zombie, or another process by now with its pid, is dead."
  (let ((host (plist-get meta :host)) (boot (plist-get meta :boot-id))
        (start (plist-get meta :proc-start)) (live-start (plist-get proc-info :proc-start)))
    (cond ((and host self-host (not (equal host self-host))) 'foreign)
          ((and boot self-boot-id (not (equal boot self-boot-id))) 'dead)
          ((or (not (plist-get proc-info :alive)) (plist-get proc-info :zombie)) 'dead)
          ((and start live-start (not (equal start live-start))) 'dead)
          ((eql (plist-get meta :pid) self-pid) 'self)
          (t 'live))))

(defun romacs-checkpoint--valid-modtime-p (time)
  "Non-nil when TIME is a file's modification time: not GNU's 0, no
time, nor -1, no file."
  (and time (ignore-errors (time-less-p 0 time))))

(defun romacs-checkpoint--unchanged-p (disk-state record)
  "Non-nil when DISK-STATE, (:modtime TIME :size SIZE :inode INODE), is
RECORD's file as its buffer read it: the same valid modification time,
and the size and inode its `:disk-meta' recorded."
  (let ((meta (plist-get record :disk-meta)) (recorded (plist-get record :modtime)))
    (and meta (romacs-checkpoint--valid-modtime-p recorded)
         (time-equal-p (plist-get disk-state :modtime) recorded)
         (equal (plist-get disk-state :size) (plist-get meta :size))
         (equal (plist-get disk-state :inode) (plist-get meta :inode)))))

(defun romacs-checkpoint--content-action (disk-state recorded-hash)
  "Decide whether DISK-STATE proves the text with RECORDED-HASH was saved.
An absent `:hash' requests a read.  A nil hash means the read failed."
  (cond ((not (stringp recorded-hash)) 'conflict-beside)
        ((not (plist-member disk-state :hash)) 'check-hash)
        ((equal (plist-get disk-state :hash) recorded-hash) 'already-saved)
        (t 'conflict-beside)))

(defun romacs-checkpoint--file-recovery-action (existing-modified disk-state record)
  "Choose how to recover RECORD given EXISTING-MODIFIED and DISK-STATE.
Keep local edits, avoid remote reads and restore missing or unchanged
files directly.  Return `check-hash' if the file's contents must decide."
  (cond (existing-modified 'beside)
        ((plist-get disk-state :remote) 'conflict-beside)
        ((not (plist-get disk-state :exists)) 'restore-file)
        ((romacs-checkpoint--unchanged-p disk-state record) 'restore-file)
        (t (romacs-checkpoint--content-action disk-state (plist-get record :hash)))))

(defun romacs-checkpoint--name-owner (name)
  "The process a checkpoint file NAME names, (:pid PID :proc-start TICKS
:claiming FLAG), or nil: a claim names the process recovering it."
  (when (string-match "\\`\\(checkpoint\\|claiming\\)-\\([0-9]+\\)-\\([^-.]+\\)[-.]" name)
    (let ((token (match-string 3 name)))
      (list :pid (string-to-number (match-string 2 name))
            :proc-start (and (string-match-p "\\`[0-9]+\\'" token) token)
            :claiming (equal (match-string 1 name) "claiming")))))

(defun romacs-checkpoint--original-name (name)
  "NAME, a checkpoint's file name, without the claims made on it."
  (replace-regexp-in-string "\\`\\(claiming-[0-9]+-[^-]+-\\)+" "" name))

(defun romacs-checkpoint--parse-header (bytes)
  "Where the form of the session image whose first BYTES, a unibyte string,
hold its header is (session_image.rs): (START LENGTH MULTIBYTE DIGEST),
START its byte offset; nil when BYTES holds no whole header of one."
  (when (string-match "\\`ROMACS-SESSION 1\nFORM \\([0-9]+\\) \\([01]\\) \\([0-9a-f]+\\)\n" bytes)
    (let ((length (string-to-number (match-string 1 bytes))) (multibyte (equal (match-string 2 bytes) "1"))
          (digest (match-string 3 bytes)) (end (string-search "\n\n" bytes (1- (match-end 0)))))
      (and end (list (+ end 2) length multibyte digest)))))

(defun romacs-checkpoint--read-bytes (file beg end)
  "FILE's bytes from BEG to END, fewer past its end, as a unibyte string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file nil beg end)
    (buffer-string)))

(defun romacs-checkpoint--read-header (file)
  "Session image FILE's `romacs-checkpoint--parse-header'; signal when it
is no image."
  (let ((size (file-attribute-size (file-attributes file))) (read 4096) where)
    (while (and (not (setq where (romacs-checkpoint--parse-header
                                  (romacs-checkpoint--read-bytes file 0 (min read size)))))
                (< read size))
      (setq read (* read 8)))
    (or where (error "Not a session image: %s" file))))

(defun romacs-checkpoint--read-form (file)
  "The printed form of session image FILE, its digest checked, read from
its header and form alone, never its text; signal when FILE is no image."
  (pcase-let* ((`(,start ,length ,multibyte ,digest) (romacs-checkpoint--read-header file))
               (bytes (romacs-checkpoint--read-bytes file start (+ start length))))
    (unless (and (= (length bytes) length) (equal (secure-hash 'sha1 bytes) digest))
      (error "Session image form differs from its digest: %s" file))
    (if multibyte (decode-coding-string bytes 'utf-8-emacs t) bytes)))

(defun romacs-checkpoint--read-meta (file)
  "The `:checkpoint' plist of checkpoint FILE, or nil when it cannot be read."
  (ignore-errors
    (plist-get (car (read-from-string (romacs-checkpoint--read-form file))) :checkpoint)))

(defun romacs-checkpoint--live-by-name (owner)
  "`self' or `live' when OWNER, the process a checkpoint's name names, is
alive here as that same process, its start time the one named; else nil."
  (let ((pid (plist-get owner :pid)) (start (plist-get owner :proc-start)))
    (when (and pid start)
      (let ((info (romacs-checkpoint--proc-info pid)))
        (and (plist-get info :alive) (not (plist-get info :zombie))
             (equal start (plist-get info :proc-start))
             (if (eql pid (emacs-pid)) 'self 'live))))))

(defun romacs-checkpoint--file-status (file)
  "Whether checkpoint FILE's process is `self', `live', `dead' or
`foreign'; `untrusted' when FILE is no private file of this user's.  A
process its name names, alive, decides unread
\(`romacs-checkpoint--live-by-name'); a claim is its claimer's, on the
checkpoint's host."
  (let ((owner (romacs-checkpoint--name-owner (file-name-nondirectory file))))
    (cond ((not (romacs-checkpoint--trusted-file-p file)) 'untrusted)
          ((romacs-checkpoint--live-by-name owner))
          (t (let* ((meta (romacs-checkpoint--read-meta file))
                    (whose (if (or (plist-get owner :claiming) (null meta))
                               (plist-put (copy-sequence owner) :host (plist-get meta :host))
                             meta)))
               (and (plist-get whose :pid)
                    (romacs-checkpoint--owner-status
                     whose (emacs-pid) (romacs-checkpoint--boot-id) (system-name)
                     (romacs-checkpoint--proc-info (plist-get whose :pid)))))))))

;;;###autoload
(defun romacs-checkpoint-stale ()
  "The stale checkpoints, newest first: those whose process is gone,
claims of a recovery that did not finish included.  None, with a
warning, when their directory is no private one of this user's."
  (warm-restart--locally
    (let ((directory (romacs-checkpoint--directory)))
      (cond
       ((not (file-directory-p directory)) nil)
       ((not (romacs-checkpoint--trusted-dir-p directory))
        (display-warning 'romacs-checkpoint
                         (format "Not recovering checkpoints: %s is not a private directory of yours" directory))
        nil)
       (t
        (sort (seq-filter (lambda (file) (eq (romacs-checkpoint--file-status file) 'dead))
                          (directory-files directory t "\\`\\(checkpoint\\|claiming\\)-.*\\.image\\'"))
              :key (lambda (file) (file-attribute-modification-time (file-attributes file)))
              :lessp #'time-less-p :reverse t))))))

;;;; Recovering

(defun romacs-checkpoint--claim-name (file)
  "A free name for this process's claim of FILE, in the checkpoint directory.
One more of its prefix, which `romacs-checkpoint--original-name' takes
off again, tells it from an earlier claim of a namesake."
  (romacs-checkpoint--own)
  (cl-loop with prefix = (format "claiming-%d-%s-" (emacs-pid) romacs-checkpoint--token)
           with name = (romacs-checkpoint--original-name (file-name-nondirectory file))
           for prefixes from 1
           for claim = (expand-file-name (concat (string-join (make-list prefixes prefix)) name)
                                         (romacs-checkpoint--directory))
           unless (file-exists-p claim) return claim))

(defun romacs-checkpoint--take (file &optional claim)
  "Rename FILE, a stale checkpoint or a restart's image, to CLAIM, by
default a free `romacs-checkpoint--claim-name': a claim of this
process's, stale once this process is gone.  Return it.  Signal when
FILE cannot be renamed or is no private file of this user's."
  (unless (romacs-checkpoint--trusted-file-p file) (error "%s is not a private file of yours" file))
  (romacs-checkpoint--private-directory)
  (let ((claim (or claim (romacs-checkpoint--claim-name file))))
    (rename-file file claim nil)
    claim))

;; An image from its claim to its end.  Where it is is read from the disk,
;; never inferred from a name: a quit may land just after the rename.
(cl-defstruct (romacs-checkpoint--image (:constructor romacs-checkpoint--image (source)))
  "A session image under restore, or one that was.
SOURCE is the name it was asked for by, CLAIM the name this process
renames it to, nil until then, and CLAIMED non-nil once it did."
  source claim claimed)

(defun romacs-checkpoint--image-file (image)
  "The file IMAGE is in now; nil once it is settled and gone."
  (let ((source (romacs-checkpoint--image-source image)) (claim (romacs-checkpoint--image-claim image)))
    (seq-find #'file-exists-p (cond ((romacs-checkpoint--image-claimed image) (list claim))
                                    (claim (list source claim))
                                    (t (list source))))))

(defun romacs-checkpoint--claim (image)
  "Claim IMAGE (`romacs-checkpoint--take'); the claim, or nil when it
cannot be made, as when another session claimed it first."
  (let* ((source (romacs-checkpoint--image-source image)) (claim (romacs-checkpoint--claim-name source)))
    (setf (romacs-checkpoint--image-claim image) claim)
    (ignore-errors (romacs-checkpoint--take source claim))
    (when (file-exists-p claim)
      (setf (romacs-checkpoint--image-claimed image) t)
      claim)))

(defun romacs-checkpoint--modified-p (buffer)
  "Non-nil when BUFFER is live and holds edits."
  (and (buffer-live-p buffer) (buffer-modified-p buffer)))

(defun romacs-checkpoint--file-hash (file record)
  "The `buffer-hash' of FILE's text read as RECORD's buffer read it: its
bytes when that was unibyte, else decoded with its `:coding'; nil when
FILE cannot be read."
  (let ((coding (plist-get record :coding)))
    (ignore-errors
      (with-temp-buffer
        (if (plist-get record :unibyte)
            (progn (set-buffer-multibyte nil) (insert-file-contents-literally file))
          (let ((coding-system-for-read (and (coding-system-p coding) coding)))
            (insert-file-contents file)))
        (buffer-hash)))))

(defun romacs-checkpoint--disk-state (file)
  "Read local FILE's visited target metadata, or nil if missing."
  (when-let* ((attributes (romacs-checkpoint--visited-attributes file)))
    (list :exists t :modtime (file-attribute-modification-time attributes)
          :size (file-attribute-size attributes)
          :inode (file-attribute-inode-number attributes))))

(defun romacs-checkpoint--inspect-file (file record)
  "Inspect FILE's visitor and disk state for recovery of RECORD."
  (let* ((local (romacs-checkpoint--local-p file))
         (visitor (if local (find-buffer-visiting file) (get-file-buffer file)))
         (modified (romacs-checkpoint--modified-p visitor))
         (state (if local (romacs-checkpoint--disk-state file) '(:remote t)))
         (action (romacs-checkpoint--file-recovery-action modified state record)))
    (if (eq action 'check-hash)
        (romacs-checkpoint--content-action
         (list :hash (romacs-checkpoint--file-hash file record)) (plist-get record :hash))
      action)))

(defun romacs-checkpoint--visited-file (buffer)
  "The file BUFFER visits, or its base does: a save there writes its text."
  (buffer-file-name (or (buffer-base-buffer buffer) buffer)))

(defun romacs-checkpoint--text-recovery-action (modified file)
  "Recover text beside a namesake with MODIFIED text or a visited FILE."
  (if (or modified file) 'beside 'restore-text))

(defun romacs-checkpoint--unsaved-record-p (record)
  "Non-nil when image RECORD holds unsaved text.  Each record of a
checkpoint does; a restart's image also carries views, saved files and
text nobody typed.  A text's record says whether someone typed it
\(`warm-restart-unsaved-p'); an older image's says only whether it was
read-only.  A view's record says what of its package's data is
unsaved (`warm-restart-unsaved-data-function'); an older image's says
nothing, and any data in it may be."
  (pcase (plist-get record :strategy)
    ;; Edited, or gone from the disk.
    ('file (plist-get record :blob))
    ('text (if (plist-member record :typed) (plist-get record :typed)
             (and (plist-get record :modified) (not (plist-get record :read-only)))))
    ('handler (if (plist-member record :unsaved) (plist-get record :unsaved) (plist-get record :misc)))))

(defun romacs-checkpoint--record-action (record)
  "Choose how to recover RECORD given its destination here and on disk.
A package's own data (a chat's draft) comes back as text: its handler
restores into a session it was handed, not a crash's."
  (let ((file (plist-get record :file)))
    (pcase (plist-get record :strategy)
      ('handler 'data-beside)
      ((and 'file (guard file)) (romacs-checkpoint--inspect-file file record))
      (_ (let ((buffer (get-buffer (plist-get record :name))))
           (romacs-checkpoint--text-recovery-action
            (romacs-checkpoint--modified-p buffer)
            (and buffer (romacs-checkpoint--visited-file buffer))))))))

(defun romacs-checkpoint--beside-header (action record)
  "The header line of RECORD's text recovered beside its buffer by ACTION."
  (propertize (pcase action
                ('conflict-beside
                 (let ((file (plist-get record :file)))
                   (format "Recovered from crash checkpoint; %s changed on disk since checkpoint, or is remote"
                           (if (romacs-checkpoint--local-p file) (abbreviate-file-name file) file))))
                ('data-beside (format "Recovered from crash checkpoint; what %s had saved" (plist-get record :name)))
                (_ (format "Recovered from crash checkpoint; kept the existing buffer %s" (plist-get record :name))))
              'face 'warning))

(defun romacs-checkpoint--beside (record blobs buffers action)
  "Recover RECORD from BLOBS in a non-file buffer offered for save on exit.
Register it in BUFFERS for verification and return the result of ACTION."
  (let ((text (or (plist-get record :unsaved)
                  (warm-restart--rescued-text record blobs '(error "its session ended first"))))
        (name (plist-get record :name)))
    (if (not text)
        (list :buffer name :action action :lost t)
      (with-current-buffer (generate-new-buffer (format "%s (recovered)" name))
        (warm-restart--put-text text (plist-get record :unibyte))
        (setq default-directory (or (plist-get record :directory) default-directory))
        (setq-local header-line-format (romacs-checkpoint--beside-header action record))
        (setq-local buffer-offer-save t)
        (warm-restart--take-id (plist-get record :id))
        (set-buffer-modified-p t)
        (goto-char (max (point-min) (min (or (plist-get record :point) 1) (point-max))))
        (puthash (plist-get record :id) (current-buffer) buffers)
        (list :buffer name :action action :into (buffer-name) :conflict (eq action 'conflict-beside))))))

(defun romacs-checkpoint--restore (record blobs buffers action)
  "Restore RECORD as warm restart does, in BUFFERS; its result, `:lost'
when no buffer holds its text."
  (let* ((problems (warm-restart--restore-one record blobs buffers))
         (buffer (gethash (plist-get record :id) buffers)))
    (append (list :buffer (plist-get record :name) :action action
                  :into (and (buffer-live-p buffer) (buffer-name buffer)))
            (and problems (list :problems (mapcar (lambda (p) (plist-get p :reason)) problems)))
            (and (not (buffer-live-p buffer)) (list :lost t)))))

(defun romacs-checkpoint--recover-record (record blobs buffers)
  "Recover RECORD with BLOBS into BUFFERS; its result plist.
One whose buffer a newer image brought back is `superseded'."
  (let* ((id (plist-get record :id)) (seen romacs-checkpoint--recovered)
         (action (if (and seen (gethash id seen)) 'superseded (romacs-checkpoint--record-action record)))
         (result (pcase action
                   ((or 'superseded 'already-saved) (list :buffer (plist-get record :name) :action action))
                   ((or 'beside 'conflict-beside 'data-beside) (romacs-checkpoint--beside record blobs buffers action))
                   (_ (romacs-checkpoint--restore record blobs buffers action)))))
    (when (and seen (not (plist-get result :lost))) (puthash id t seen))
    result))

(defun romacs-checkpoint--unsaved-records (form)
  "FORM's records of unsaved text in restoring order, each to come back modified."
  (cl-loop for record in (warm-restart--ordered (plist-get form :buffers))
           when (romacs-checkpoint--unsaved-record-p record)
           collect (plist-put (copy-sequence record) :modified t)))

(defun romacs-checkpoint--recover-image (claim)
  "Recover the buffers of checkpoint CLAIM: (:file CLAIM :records RESULTS
:ok FLAG :left-out NAMES), NAMES the unsaved buffers it never held."
  (require 'warm-restart)
  (pcase-let* ((`(,form . ,blobs) (warm-restart--read claim))
               (buffers (make-hash-table :test #'equal))
               (records (romacs-checkpoint--unsaved-records form))
               (results (mapcar (lambda (record) (romacs-checkpoint--recover-record record blobs buffers))
                                records))
               (problem (or (car (warm-restart--verify records buffers))
                            (cl-loop for r in results for reason = (car (plist-get r :problems))
                                     when reason return (list :buffer (plist-get r :buffer) :reason reason)))))
    (list :file claim :records results :ok (not (or problem (cl-some (lambda (r) (plist-get r :lost)) results)))
          :error (and problem (format "%s: %s" (plist-get problem :buffer) (plist-get problem :reason)))
          :left-out (cl-loop for e in (plist-get form :lost) when (plist-get e :unsaved)
                             collect (plist-get e :buffer)))))

(defun romacs-checkpoint--hooks (on)
  "Add, when ON, else remove, the hooks deleting this session's checkpoint
once its text is saved or let go, and keeping it at an unconfirmed end."
  (dolist (hook '((after-save-hook . romacs-checkpoint--after-save)
                  (kill-emacs-hook . romacs-checkpoint--at-exit)))
    (if on (add-hook (car hook) (cdr hook)) (remove-hook (car hook) (cdr hook)))))

(defun romacs-checkpoint--recovered-buffers (result)
  "The live buffers RESULT's records brought edits back into."
  (cl-loop for r in (plist-get result :records)
           for buffer = (and (not (eq (plist-get r :action) 'already-saved))
                             (plist-get r :into) (get-buffer (plist-get r :into)))
           when (romacs-checkpoint--modified-p buffer) collect buffer))

(defun romacs-checkpoint--covers-p (buffers)
  "Non-nil when this session's checkpoint on disk holds the text of each of
BUFFERS as it is now: its id among those written, at its current tick."
  (and romacs-checkpoint--file (file-exists-p romacs-checkpoint--file)
       (cl-every (lambda (buffer)
                   (with-current-buffer buffer
                     (let ((id (warm-restart--buffer-id)))
                       (and (member id romacs-checkpoint--last-ids)
                            (eql (cadr (assoc id romacs-checkpoint--last-signature))
                                 (buffer-chars-modified-tick))))))
                 buffers)))

(defun romacs-checkpoint--hold (buffers)
  "Non-nil once this session's own checkpoint holds the text of BUFFERS
\(`romacs-checkpoint--covers-p'), written now, with its hooks on even when
the mode is off."
  (or (null buffers)
      (progn (romacs-checkpoint--hooks t) (romacs-checkpoint-now) (romacs-checkpoint--covers-p buffers))))

(defun romacs-checkpoint--settle (result)
  "Delete RESULT's checkpoint once it is recovered whole and this session's
own holds the edits it brought back (`romacs-checkpoint--hold'); else it
stays.  RESULT, `:ok' nil and an `:error' if it stayed."
  (if (not (plist-get result :ok))
      result
    (condition-case err
        (if (romacs-checkpoint--hold (romacs-checkpoint--recovered-buffers result))
            (progn (delete-file (plist-get result :file)) result)
          (append (list :ok nil :error "replacement checkpoint did not cover recovered buffers") result))
      ((error quit) (if (file-exists-p (plist-get result :file))
                        (append (list :ok nil :error (error-message-string err)) result)
                      result)))))

(defun romacs-checkpoint--recover-file (file)
  "Claim stale checkpoint FILE and recover it; its result, or nil when
another session claimed it first.  Cut short, by a quit too, the result
has an `:error' and names the file the text is in."
  (let ((image (romacs-checkpoint--image file)))
    (condition-case err
        (when-let* ((claim (romacs-checkpoint--claim image)))
          (romacs-checkpoint--settle (romacs-checkpoint--recover-image claim)))
      ((error quit) (when-let* ((file (romacs-checkpoint--image-file image)))
                      (list :file file :ok nil :error (error-message-string err)))))))

;;;; Reporting

(defun romacs-checkpoint--summary (results)
  "One line on RESULTS, and whether it is a warning: a conflict, a failure,
or unsaved buffers the checkpoints never held."
  (let* ((records (mapcan (lambda (r) (copy-sequence (plist-get r :records))) results))
         (conflicts (cl-count-if (lambda (r) (plist-get r :conflict)) records))
         (failed (cl-remove-if (lambda (r) (plist-get r :ok)) results))
         (left-out (mapcan (lambda (r) (copy-sequence (plist-get r :left-out))) results)))
    (cons (concat (format "Recovered %d buffer%s from %d crash checkpoint%s"
                          (length records) (if (= (length records) 1) "" "s")
                          (length results) (if (= (length results) 1) "" "s"))
                  (if (> conflicts 0) (format "; %d changed on disk since, recovered beside them" conflicts) "")
                  (mapconcat (lambda (r) (format "; kept %s: %s" (plist-get r :file) (or (plist-get r :error) "text lost")))
                             failed "")
                  (if left-out (format "; never checkpointed, lost: %s" (string-join left-out ", ")) ""))
          (or (> conflicts 0) (and failed t) (and left-out t)))))

(defun romacs-checkpoint--announce (results)
  "Say what RESULTS recovered: a warning for a conflict or a failure."
  (when results
    (pcase-let ((`(,line . ,warn) (romacs-checkpoint--summary results)))
      (if warn (display-warning 'romacs-checkpoint line) (message "%s" line)))))

;;;###autoload
(defun romacs-checkpoint-recover ()
  "Recover every stale checkpoint (`romacs-checkpoint-stale'), newest first.
Each buffer comes back modified; a file changed on disk since comes back
beside it.  A checkpoint is deleted once this session's own checkpoint
holds what it recovered, and kept when any of it failed.  Return the
results, also in `romacs-checkpoint-last-report'."
  (interactive)
  (let* ((romacs-checkpoint--recovered (make-hash-table :test #'equal))
         (results (warm-restart--locally
                    (delq nil (mapcar #'romacs-checkpoint--recover-file (romacs-checkpoint-stale))))))
    (setq romacs-checkpoint-last-report results)
    (when (called-interactively-p 'any)
      (if results (romacs-checkpoint--announce results) (message "No stale checkpoint")))
    results))

;;;###autoload
(defun romacs-checkpoint-discard ()
  "Delete every stale checkpoint, asking first when called interactively.
Return how many were deleted."
  (interactive)
  (let ((stale (romacs-checkpoint-stale)))
    (if (and stale (or (not (called-interactively-p 'any))
                       (yes-or-no-p (format "Delete %d stale checkpoint%s and the text in them? "
                                            (length stale) (if (cdr stale) "s" "")))))
        (progn (warm-restart--locally (mapc (lambda (file) (ignore-error file-missing (delete-file file))) stale))
               (length stale))
      0)))

;;;###autoload
(defun romacs-checkpoint-status ()
  "This session's checkpointing: (:mode FLAG :file FILE :stale COUNT), and
said in the echo area when called interactively."
  (interactive)
  (romacs-checkpoint--own)
  (let ((status (list :mode romacs-checkpoint-mode :file romacs-checkpoint--file
                      :stale (length (romacs-checkpoint-stale)))))
    (when (called-interactively-p 'any)
      (message "Checkpoints %s; this session's: %s; stale: %d" (if romacs-checkpoint-mode "on" "off")
               (or romacs-checkpoint--file "none") (plist-get status :stale)))
    status))

(defun romacs-checkpoint--describe (result)
  "Lines describing one checkpoint's recovery RESULT."
  (concat (format "%s: %s\n" (plist-get result :file)
                  (cond ((plist-get result :error)) ((plist-get result :ok) "recovered, deleted")
                        (t "kept: some text was not recovered")))
          (mapconcat (lambda (r) (format "  %s: %s%s\n" (plist-get r :buffer) (plist-get r :action)
                                         (if (plist-get r :into) (format " into %s" (plist-get r :into)) "")))
                     (plist-get result :records) "")))

;;;###autoload
(defun romacs-checkpoint-report ()
  "Show this session's checkpointing and its last recovery, in *Romacs Checkpoint*."
  (interactive)
  (let ((status (romacs-checkpoint-status)))
    (with-current-buffer (get-buffer-create "*Romacs Checkpoint*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Checkpoints: %s\nThis session's: %s\nStale: %d\n\n"
                        (if (plist-get status :mode) "on" "off") (or (plist-get status :file) "none")
                        (plist-get status :stale)))
        (insert (if romacs-checkpoint-last-report
                    (mapconcat #'romacs-checkpoint--describe romacs-checkpoint-last-report "")
                  "No recovery in this session.\n")))
      (special-mode)
      (display-buffer (current-buffer)))))

;;;; Starting

(defun romacs-checkpoint-restart-under-way-p ()
  "Non-nil when this session restores a planned restart's image: the
server has one to adopt, `--restore' started it, or its restore ran or waits."
  (or romacs-checkpoint--inhibit-recovery
      (member "--restore" command-line-args)
      (bound-and-true-p warm-restart-last-report)
      (cl-some (lambda (timer) (let ((f (timer--function timer)))
                                 (and (symbolp f) (string-prefix-p "warm-restart--" (symbol-name f)))))
               timer-list)
      (and (bound-and-true-p romacs-server-name)
           (warm-restart--pending-image romacs-server-name))))

(defun romacs-checkpoint--startup-check ()
  "At a session's start, recover the stale checkpoints, or say there are
some (`romacs-checkpoint-auto-recover'); not after a planned restart."
  (unless (romacs-checkpoint-restart-under-way-p)
    (if romacs-checkpoint-auto-recover
        (romacs-checkpoint--announce (romacs-checkpoint-recover))
      (when-let* ((stale (romacs-checkpoint-stale)))
        (display-warning 'romacs-checkpoint
                         (substitute-command-keys
                          (format "%d crash checkpoint%s hold unsaved text: \\[romacs-checkpoint-recover] recovers, \\[romacs-checkpoint-discard] deletes"
                                  (length stale) (if (cdr stale) "s" ""))))))))

(defun romacs-checkpoint--start ()
  "Start the idle timer and the hooks; at a session's start, look for
stale checkpoints once, from the command loop."
  (when (timerp romacs-checkpoint--timer) (cancel-timer romacs-checkpoint--timer))
  (setq romacs-checkpoint--timer
        (run-with-idle-timer romacs-checkpoint-idle-delay t #'romacs-checkpoint--on-idle))
  (romacs-checkpoint--hooks t)
  (unless (or noninteractive (eql romacs-checkpoint--checked (emacs-pid)))
    (setq romacs-checkpoint--checked (emacs-pid))
    (run-at-time 0 nil #'romacs-checkpoint--startup-check)))

(defun romacs-checkpoint--stop ()
  "Stop the idle timer and the hooks, and delete this session's checkpoint."
  (when (timerp romacs-checkpoint--timer) (cancel-timer romacs-checkpoint--timer))
  (setq romacs-checkpoint--timer nil)
  (romacs-checkpoint--hooks nil)
  (romacs-checkpoint--clear))

;;;###autoload
(define-minor-mode romacs-checkpoint-mode
  "Toggle idle checkpoints of the buffers holding unsaved text.
On, a session idle for `romacs-checkpoint-idle-delay' seconds writes the
unsaved buffers to its own checkpoint (`romacs-checkpoint-now'), deleted
when a save leaves none and when the session ends with nothing unsaved,
its text let go when asked, or carried by a planned restart; an end
nobody confirmed keeps it (`romacs-checkpoint--at-exit').  An interactive
session, turning this on, recovers the checkpoints crashed sessions left
\(`romacs-checkpoint-auto-recover').  Off, the timer and hooks go, and so
does this session's checkpoint."
  :global t
  :group 'romacs-checkpoint
  (if romacs-checkpoint-mode (romacs-checkpoint--start) (romacs-checkpoint--stop)))

(provide 'romacs-checkpoint)
;;; romacs-checkpoint.el ends here
