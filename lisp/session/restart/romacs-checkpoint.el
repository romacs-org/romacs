;;; romacs-checkpoint.el --- The session's image, written while idle, gone on from after its end  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-checkpoint-mode' writes the session's image while it is idle
;; (romacs-checkpoint-write.el), in place of auto-save files, and a starting
;; session goes on from the one the last session left: a crash, a kill and a
;; reboot come back as a planned restart does, windows and all, but for the
;; live files, which are named and not loaded.  `romacs --clean' and
;; `romacs-restart-clean' leave the workspace out.
;;
;; An image whose process is gone is stale.  A process is told from a later
;; one with its pid by its start time, and a reboot by the boot id; another
;; host's image, on a shared disk, is never touched, nor is a live
;; session's, and another server's workspace waits for that server.  A
;; session claims an image by renaming it, so two starting sessions never
;; both take it, and a claim whose claimer died is stale in turn: only its
;; unsaved text comes back then, as does that of every older image.  A
;; directory or file that is not this user's private one is never read.
;;
;; Text nobody handed over is checked against the disk.  A file changed
;; since comes back beside it, as "NAME (recovered)" visiting no file, and
;; is never written.  A text comes back once, from the newest image holding
;; it.  An image is let go of by one rule (`romacs-checkpoint--let-go'): this
;; session's own image, landed and lasting, holds each unsaved text of it, or
;; the text's file does.  Any other stays, and a warning names it.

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
(declare-function warm-restart-unsaved-p "warm-restart-capture" ())
(declare-function warm-restart--unsaved-data "warm-restart-capture" ())
(declare-function timer--function "timer" (timer))
(defvar warm-restart-last-report)
(defvar warm-restart-unattended)
(defvar romacs-server-name)

(defvar romacs-checkpoint--start-with nil
  "How this session starts, as its command line says (cli.rs): `restore'
when it was given an image, `clean' when the workspace of the one before
stays away and only its unsaved text comes back, or nil.")

(defvar romacs-checkpoint-restore-function nil
  "Restores a session image file, over this session at its start with a
second argument non-nil, `found' when nobody told this session to go on
from it; warm-restart.el sets it.")

(defvar romacs-checkpoint--checked nil
  "The pid of the session that looked for stale checkpoints at its start.")

(defvar romacs-checkpoint--recovered nil
  "During a recovery, a hash table of what need not come back from an older
image: the id of each buffer it brought back, with the buffer, and each
`romacs-checkpoint--same-text' of a newer image, with t, as has each file
read for these.")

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

(defun romacs-checkpoint--unchanged-p (attributes record)
  "Non-nil when ATTRIBUTES are of RECORD's file as its buffer read it: the
same modification time, neither GNU's 0, no time, nor -1, no file, and the
size and inode its `:disk-meta' recorded."
  (let ((meta (plist-get record :disk-meta)) (recorded (plist-get record :modtime)))
    (and meta recorded (ignore-errors (time-less-p 0 recorded))
         (time-equal-p (file-attribute-modification-time attributes) recorded)
         (equal (file-attribute-size attributes) (plist-get meta :size))
         (equal (file-attribute-inode-number attributes) (plist-get meta :inode)))))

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
            :lessp #'time-less-p :reverse t)))))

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
FILE cannot be renamed, as an older build's kept on another file system,
where a copy cut short would leave two, or is no private file of this
user's."
  (unless (romacs-checkpoint--trusted-file-p file) (error "%s is not a private file of yours" file))
  (let ((claim (or claim (romacs-checkpoint--claim-name file))))
    (unless (cl-flet ((device (name) (file-attribute-device-number (file-attributes name))))
              (equal (device file) (device (romacs-checkpoint--private-directory))))
      (error "%s is on another file system" file))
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
  "Claim IMAGE (`romacs-checkpoint--take'), then remove the pending record
naming it; the claim, or nil when it cannot be made, as when another
session claimed it first or it is kept elsewhere
\(`romacs-checkpoint--ours-p').  In that order: until the claim is made the
record leads its server's next start to the image, and after it the claim
is found once this process is gone (`romacs-checkpoint-stale')."
  (let* ((source (romacs-checkpoint--image-source image)) (claim (romacs-checkpoint--claim-name source)))
    (setf (romacs-checkpoint--image-claim image) claim)
    (when (romacs-checkpoint--ours-p source) (ignore-errors (romacs-checkpoint--take source claim)))
    (when (file-exists-p claim)
      (setf (romacs-checkpoint--image-claimed image) t)
      (with-demoted-errors "warm-restart: %S" (warm-restart--withdraw-pending source))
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

(defun romacs-checkpoint--saved-p (record)
  "Whether RECORD's file, a local one, is read and holds its text."
  (let ((file (plist-get record :file)) (hash (plist-get record :hash)))
    (and file hash (romacs-checkpoint--local-p file) (equal (romacs-checkpoint--file-hash file record) hash))))

(defun romacs-checkpoint--file-action (file record)
  "How RECORD's text comes back given its FILE's visitor here and FILE on
disk, read only when nothing else decides: beside edits made here, and
beside a remote file, which is not asked, or one changed since."
  (let* ((local (romacs-checkpoint--local-p file))
         (attributes (and local (romacs-checkpoint--visited-attributes file))))
    (cond ((romacs-checkpoint--modified-p (if local (find-buffer-visiting file) (get-file-buffer file))) 'beside)
          ((not local) 'conflict-beside)
          ((or (null attributes) (romacs-checkpoint--unchanged-p attributes record)) 'restore-file)
          ((romacs-checkpoint--saved-p record) 'already-saved)
          (t 'conflict-beside))))

(defun romacs-checkpoint--unsaved-record-p (record)
  "Non-nil when image RECORD holds unsaved text, as `warm-restart-unsaved-p'
and `warm-restart--file-gone-p' said of its buffer, read-only or not: an
image also carries views, saved files and text nobody typed.  A view's
record says what of its package's data is unsaved
\(`warm-restart-unsaved-data-function'); an older image's says nothing,
and any data in it may be."
  (pcase (plist-get record :strategy)
    ;; Edited, or gone from the disk.
    ('file (plist-get record :blob))
    ('text (plist-get record :modified))
    ('handler (if (plist-member record :unsaved) (plist-get record :unsaved) (plist-get record :misc)))))

(defun romacs-checkpoint--record-action (record)
  "Choose how to recover RECORD given its destination here and on disk.
A package's own data (a chat's draft) comes back as text: its handler
restores into a session it was handed, not a crash's."
  (let ((file (plist-get record :file)))
    (pcase (plist-get record :strategy)
      ('handler 'data-beside)
      ((and 'file (guard file)) (romacs-checkpoint--file-action file record))
      (_ (let ((buffer (get-buffer (plist-get record :name))))
           (if (or (romacs-checkpoint--modified-p buffer)
                   (and buffer (buffer-file-name (or (buffer-base-buffer buffer) buffer))))
               'beside
             'restore-text))))))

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

(defun romacs-checkpoint--same-text (record)
  "What tells RECORD's unsaved text from another record's: its buffer's id
and the text's hash, or the text a view's package gave."
  (list (plist-get record :id) (or (plist-get record :unsaved) (plist-get record :hash))))

(defun romacs-checkpoint--newer-p (file other)
  "Whether image FILE was written after image OTHER: every session puts two
images in the same order, so of two copies of a text just one is let go."
  (let ((time (lambda (file) (file-attribute-modification-time (file-attributes file))))
        (name (lambda (file) (romacs-checkpoint--original-name (file-name-nondirectory file)))))
    (or (time-less-p (funcall time other) (funcall time file))
        (and (time-equal-p (funcall time other) (funcall time file))
             (string< (funcall name other) (funcall name file))))))

(defun romacs-checkpoint--note-newer (claim seen)
  "Note in SEEN the unsaved text of whole images newer than CLAIM that
another session has, each read once.  One that ended between writing its own
image and letting go of the one it restored left both, and another
starting session took the newer: its text comes back there."
  (dolist (file (directory-files (file-name-directory claim) t "\\.image\\'"))
    (when (and (eq (romacs-checkpoint--file-status file) 'live) (not (gethash file seen))
               (romacs-checkpoint--newer-p file claim))
      (puthash file t seen)
      (dolist (record (ignore-errors (plist-get (car (warm-restart--read file)) :buffers)))
        (when (romacs-checkpoint--unsaved-record-p record) (puthash (romacs-checkpoint--same-text record) t seen))))))

(defun romacs-checkpoint--here (record)
  "The buffer here RECORD's text is in already, or nil: one this recovery
brought back from a newer image, or its own with the text RECORD holds."
  (let ((id (plist-get record :id)))
    (or (and romacs-checkpoint--recovered (gethash id romacs-checkpoint--recovered))
        (and (plist-get record :hash)
             (cl-find-if (lambda (buffer)
                           (and (equal (buffer-local-value 'warm-restart-buffer-id buffer) (cons id buffer))
                                (equal (buffer-hash buffer) (plist-get record :hash))))
                         (buffer-list))))))

(defun romacs-checkpoint--recover-record (record blobs buffers)
  "Recover RECORD with BLOBS into BUFFERS; its result plist.
`here' when its text need not come back, and `elsewhere' when another
session has a newer image holding it."
  (let* ((seen romacs-checkpoint--recovered) (here (romacs-checkpoint--here record))
         (action (cond (here 'here)
                       ((and seen (gethash (romacs-checkpoint--same-text record) seen)) 'elsewhere)
                       (t (romacs-checkpoint--record-action record)))))
    (when here (puthash (plist-get record :id) here buffers))
    (prog1 (pcase action
             ((or 'here 'elsewhere 'already-saved) (list :buffer (plist-get record :name) :action action))
             ((or 'beside 'conflict-beside 'data-beside) (romacs-checkpoint--beside record blobs buffers action))
             (_ (romacs-checkpoint--restore record blobs buffers action)))
      (when-let* ((buffer (and seen (gethash (plist-get record :id) buffers)))) (puthash (plist-get record :id) buffer seen)))))

(defun romacs-checkpoint--unsaved-records (form)
  "FORM's records of unsaved text in restoring order, each to come back modified."
  (cl-loop for record in (warm-restart--ordered (plist-get form :buffers))
           when (romacs-checkpoint--unsaved-record-p record)
           collect (plist-put (copy-sequence record) :modified t)))

(defun romacs-checkpoint--recover-image (image)
  "Recover the buffers of IMAGE, claimed, and let go of it: (:file FILE
:records RESULTS :ok FLAG :error WHY :left-out NAMES), WHY it stays, and
NAMES the unsaved buffers it never held."
  (require 'warm-restart)
  (pcase-let* ((claim (romacs-checkpoint--image-file image))
               (`(,form . ,blobs) (warm-restart--read claim))
               (buffers (make-hash-table :test #'equal))
               (records (progn (when romacs-checkpoint--recovered
                                 (romacs-checkpoint--note-newer claim romacs-checkpoint--recovered))
                               (romacs-checkpoint--unsaved-records form)))
               (results (mapcar (lambda (record) (romacs-checkpoint--recover-record record blobs buffers)) records))
               (brought (cl-loop for record in records for result in results
                                 unless (eq (plist-get result :action) 'here) collect record))
               (problem (or (car (warm-restart--verify brought buffers))
                            (cl-loop for r in results for reason = (car (plist-get r :problems))
                                     when reason return (list :buffer (plist-get r :buffer) :reason reason))))
               (why (if problem (format "%s: %s" (plist-get problem :buffer) (plist-get problem :reason))
                      (romacs-checkpoint--let-go image records buffers))))
    (list :file claim :records results :ok (not why) :error why
          :left-out (cl-loop for e in (plist-get form :lost) when (plist-get e :unsaved)
                             collect (plist-get e :buffer)))))

(defun romacs-checkpoint--hooks (on)
  "Add, when ON, else remove, the hook writing this session's image at an
end nobody confirmed and deleting it at one the user did."
  (funcall (if on #'add-hook #'remove-hook) 'kill-emacs-hook #'romacs-checkpoint--at-exit))

(defun romacs-checkpoint--recovered-p (result)
  "Whether RESULT's records brought edits back that are still here."
  (cl-some (lambda (r) (when-let* ((name (plist-get r :into))) (romacs-checkpoint--modified-p (get-buffer name))))
           (plist-get result :records)))

(defun romacs-checkpoint--covers-p (buffers)
  "Non-nil when this session's image on the disk holds what is unsaved in
each of BUFFERS as it is now (`romacs-checkpoint--mark'), and will."
  (let ((file (plist-get romacs-checkpoint--written :file)) (warm-restart-unattended t))
    (and file (not (plist-get romacs-checkpoint--written :uncertain)) (file-exists-p file)
         (cl-every (lambda (buffer)
                     (let ((mark (romacs-checkpoint--seen-mark (romacs-checkpoint--look buffer))))
                       (and mark (member (car mark) (plist-get romacs-checkpoint--written :ids))
                            (member mark (plist-get romacs-checkpoint--written :marks)))))
                   buffers))))

(defun romacs-checkpoint--hold (buffers)
  "Non-nil once this session's own checkpoint holds the text of BUFFERS
\(`romacs-checkpoint--covers-p'), written now, with its hooks on even when
the mode is off."
  (or (null buffers)
      (progn (romacs-checkpoint--hooks t)
             ;; One that may not last is written again.
             (when (plist-get romacs-checkpoint--written :uncertain)
               (setq romacs-checkpoint--written (list :file (romacs-checkpoint--own-file) :time 0)))
             (romacs-checkpoint-now)
             (romacs-checkpoint--covers-p buffers))))

(defun romacs-checkpoint--ours-p (file)
  "Non-nil when FILE is in one of Romacs's two image directories, an older
build's among them.  One kept anywhere else, as a supervisor's rollback
copy, is never renamed or deleted."
  (member (file-name-directory (expand-file-name file))
          (list (warm-restart--base-directory) (romacs-checkpoint--directory))))

(defun romacs-checkpoint--holder (record buffers)
  "The live buffer BUFFERS has for RECORD, whose unsaved text it has, or had
before the user went on with it; nil when a view came back without."
  (let ((buffer (gethash (plist-get record :id) buffers)))
    (and (buffer-live-p buffer)
         (or (not (stringp (plist-get record :unsaved)))
             (with-current-buffer buffer (or (warm-restart-unsaved-p) (warm-restart--unsaved-data))))
         buffer)))

(defun romacs-checkpoint--let-go (image records buffers)
  "Delete IMAGE, another session's, whose RECORDS are here in BUFFERS, a
table by id; nil, or why it stays.  Nothing else deletes one but the user
\(`romacs-checkpoint-discard'), and only this is reason to: each unsaved
text of RECORDS is in a buffer that this session's own image holds as it
is now (`romacs-checkpoint--hold'), or is proved saved in its file."
  (condition-case err
      (let ((unsaved (seq-filter #'romacs-checkpoint--unsaved-record-p records)) (held nil))
        (dolist (record unsaved)
          (if-let* ((buffer (romacs-checkpoint--holder record buffers)))
              (push buffer held)
            (unless (romacs-checkpoint--saved-p record)
              (error "%s: its text is not in this session" (plist-get record :name)))))
        (unless (romacs-checkpoint--hold held) (error "This session's own image does not hold its unsaved text"))
        (when-let* ((file (romacs-checkpoint--image-file image)) ((romacs-checkpoint--ours-p file)))
          (unless (romacs-checkpoint--remove file) (error "The disk has not removed it yet")))
        nil)
    ;; Cut short once it was gone, it had been let go.
    ((error quit) (and (romacs-checkpoint--image-file image) (error-message-string err)))))

(defun romacs-checkpoint--recover-file (file)
  "Claim stale checkpoint FILE and recover it; its result, or nil when
another session claimed it first.  Cut short, by a quit too, the result
has an `:error' and names the file the text is in."
  (let ((image (romacs-checkpoint--image file)))
    (condition-case err
        (when (romacs-checkpoint--claim image) (romacs-checkpoint--recover-image image))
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
  "Say what RESULTS recovered, if anything: a warning for a conflict or a
failure."
  (pcase-let ((`(,line . ,warn) (romacs-checkpoint--summary results)))
    (cond (warn (display-warning 'romacs-checkpoint line))
          ((cl-some #'romacs-checkpoint--recovered-p results) (message "%s" line)))))

;;;###autoload
(defun romacs-checkpoint-recover (&optional files)
  "Recover the unsaved text of every gone session, or of FILES, stale
checkpoints (`romacs-checkpoint-stale'), newest first.
Each buffer comes back modified; a file changed on disk since comes back
beside it.  A checkpoint is deleted once this session's own checkpoint
holds what it recovered, and kept when any of it failed.  Return the
results, also in `romacs-checkpoint-last-report'."
  (interactive)
  (let* ((romacs-checkpoint--recovered (make-hash-table :test #'equal))
         (results (delq nil (mapcar #'romacs-checkpoint--recover-file (or files (romacs-checkpoint-stale))))))
    (setq romacs-checkpoint-last-report results)
    (when (called-interactively-p 'any)
      (if results (message "%s" (car (romacs-checkpoint--summary results))) (message "No stale checkpoint")))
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
        (progn (mapc #'romacs-checkpoint--remove stale)
               (length stale))
      0)))

;;;###autoload
(defun romacs-checkpoint-status ()
  "This session's checkpointing: (:mode FLAG :file FILE :stale COUNT), and
said in the echo area when called interactively."
  (interactive)
  (romacs-checkpoint--own)
  (romacs-checkpoint--collect)
  (let ((status (list :mode romacs-checkpoint-mode :file (plist-get romacs-checkpoint--written :file)
                      :stale (length (romacs-checkpoint-stale)))))
    (when (called-interactively-p 'any)
      (message "Checkpoints %s; this session's: %s; stale: %d" (if romacs-checkpoint-mode "on" "off")
               (or (plist-get status :file) "none") (plist-get status :stale)))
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

(defun romacs-checkpoint--split ()
  "The stale checkpoints as (OURS . OTHERS): OURS this server's, or without
one those of sessions that were none, and any that cannot be read; OTHERS
those another server goes on from at its next start."
  (let (ours others)
    (dolist (file (romacs-checkpoint-stale))
      (let ((meta (romacs-checkpoint--read-meta file)))
        (if (or (null meta) (equal (plist-get meta :server) (bound-and-true-p romacs-server-name)))
            (push file ours)
          (push file others))))
    (cons (nreverse ours) (nreverse others))))

(defun romacs-checkpoint--workspace ()
  "The image this session goes on from: the newest a gone session of the
same server left, or nil.  Not one claimed before, whose restore did not
end well: only its unsaved text comes back (`romacs-checkpoint-recover')."
  (and romacs-checkpoint-auto-recover (not romacs-checkpoint--start-with)
       (seq-find (lambda (file)
                   (and (string-prefix-p "checkpoint-" (file-name-nondirectory file)) (romacs-checkpoint--read-meta file)))
                 (car (romacs-checkpoint--split)))))

(defun romacs-checkpoint--restoring-p ()
  "Non-nil while a session image is restored here, or once one was.  A
clean start restores none, even one a pending record still names."
  (or (eq romacs-checkpoint--start-with 'restore)
      (bound-and-true-p warm-restart--operation)
      (bound-and-true-p warm-restart-last-report)
      (and (not (eq romacs-checkpoint--start-with 'clean))
           (bound-and-true-p romacs-server-name)
           (warm-restart--pending-image romacs-server-name))))

(defun romacs-checkpoint-restart-under-way-p ()
  "Non-nil when this session goes on from another's image, whose restore
is coming, runs or ran."
  (or (romacs-checkpoint--restoring-p) (and romacs-checkpoint-mode (romacs-checkpoint--workspace))))

(defun romacs-checkpoint--unsaved-p (file)
  "Whether checkpoint FILE holds unsaved text, or cannot be read."
  (condition-case nil
      (cl-some #'romacs-checkpoint--unsaved-record-p
               (plist-get (car (read-from-string (romacs-checkpoint--read-form file))) :buffers))
    (error t)))

(defun romacs-checkpoint--recover-rest ()
  "Recover what gone sessions left unsaved (`romacs-checkpoint-auto-recover'),
and say where there is more: another server's comes back with it."
  (pcase-let* ((`(,ours . ,others) (romacs-checkpoint--split)) (auto romacs-checkpoint-auto-recover))
    (when (and auto ours) (romacs-checkpoint--announce (romacs-checkpoint-recover ours)))
    (when-let* ((left (seq-filter #'romacs-checkpoint--unsaved-p (if auto others (append ours others)))))
      (display-warning 'romacs-checkpoint
                       (substitute-command-keys
                        (format "%d session%s that ended left unsaved text: \\[romacs-checkpoint-recover] recovers it here, \\[romacs-checkpoint-discard] deletes it%s"
                                (length left) (if (cdr left) "s" "")
                                (if auto "; its own server brings it back when it starts" "")))))))

(defun romacs-checkpoint--startup-check ()
  "At a session's start, go on from the last one's image, if it left one,
and then recover what others left unsaved.  After any other restore the
same recovery follows (`warm-restart--report-later')."
  (unless (romacs-checkpoint--restoring-p)
    (if-let* ((image (romacs-checkpoint--workspace)))
        (progn (require 'warm-restart) (funcall romacs-checkpoint-restore-function image 'found))
      (romacs-checkpoint--recover-rest))))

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
  "Toggle writing this session's image while it is idle.
On, a session idle for `romacs-checkpoint-idle-delay' seconds writes what
changed to its image (`romacs-checkpoint-now'): its buffers with their
unsaved text, and its windows.  A confirmed end deletes it, and any other
keeps it (`romacs-checkpoint--at-exit').  An interactive session, turning
this on, goes on from the image of the last one, unless it was started
with --clean, and recovers what others left unsaved
\(`romacs-checkpoint-auto-recover').  Off, the timer and hooks go, and so
does this session's image."
  :global t
  :group 'romacs-checkpoint
  (if romacs-checkpoint-mode (romacs-checkpoint--start) (romacs-checkpoint--stop)))

(provide 'romacs-checkpoint)
;;; romacs-checkpoint.el ends here
