;;; warm-restart-capture.el --- Classify buffers and capture their records  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Derived from warm-restart.el (a GNU Emacs package for the same hand-off
;; between two Emacs processes) by Thanos Apollo, version 0.4.1.

;;; Commentary:
;; Decide what each live buffer needs to survive a restart and turn that
;; decision into a record and any text blobs it references.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'desktop)
(require 'warm-restart-image)
(require 'warm-restart-paths)
(require 'warm-restart-kept-out)
(require 'warm-restart-gnosis)
(require 'warm-restart-windows)

(declare-function romacs-checkpoint--meta "romacs-checkpoint-write" ())
(declare-function romacs-checkpoint--bounded-undo "romacs-checkpoint-write" (list limit))
(declare-function romacs-checkpoint--disk-meta "romacs-checkpoint-write" (record))
(declare-function romacs--session-image-write "session_image.rs" (file form buffers &optional background))

(defvar uniquify-managed)
(defvar warm-restart--deferred)
(defvar romacs-checkpoint-undo-limit)

(defcustom warm-restart-buffer-properties '(hard)
  "Text properties carried with a buffer's text: those a mode cannot
rebuild, such as `hard' newlines the user typed."
  :group 'warm-restart
  :type '(repeat symbol))

(defcustom warm-restart-regenerable-buffers
  '("\\`\\*Messages\\*\\'" "\\`\\*Completions\\*\\'" "\\`\\*Help\\*\\'"
    "\\`\\*Warnings\\*\\'" "\\`\\*Backtrace\\*\\'" "\\`\\*Compile-Log\\*\\'"
    "\\`\\*Apropos\\*\\'" "\\`\\*Buffer List\\*\\'" "\\`\\*Ibuffer\\*\\'"
    "\\`\\*Romacs\\*\\'" "\\`\\*Warm Restart\\*\\'")
  "Regexps naming generated buffers that are not carried."
  :group 'warm-restart
  :type '(repeat regexp))

(defcustom warm-restart-text-modes '(text-mode prog-mode)
  "Mode families whose buffers without a file are carried as text, besides
`fundamental-mode' itself."
  :group 'warm-restart
  :type '(repeat symbol))

;;;; Classifying buffers

(defun warm-restart--blocker ()
  "Why the current buffer cannot be handed over now, or nil."
  (run-hook-with-args-until-success 'warm-restart-blocker-functions))

(defun warm-restart--form-p ()
  "Non-nil when the current buffer holds widgets: its text is generated,
and what makes it work can't be carried.  A field may hold a password,
shown as stars its text does not have."
  (memq 'widget-before-change before-change-functions))

(defun warm-restart-unsaved-p ()
  "Non-nil when the current buffer holds unsaved text someone typed: a
modified file buffer, or a modified writable buffer.  Not a read-only
view its package fills (a mail search, the agent board), nor a form
\(`warm-restart--form-p').  A process's buffer only in a comint mode, whose
process mark ends the output: when text follows the mark (narrowing
aside), input typed and not yet sent, or when the mark is not placed."
  (and (buffer-modified-p)
       (or buffer-file-name
           (and (not buffer-read-only)
                (not (warm-restart--form-p))
                (let ((process (get-buffer-process (current-buffer))))
                  (or (not process)
                      (and (derived-mode-p 'comint-mode)
                           (let ((mark (process-mark process)))
                             (or (not (eq (marker-buffer mark) (current-buffer)))
                                 (< mark (1+ (buffer-size))))))))))
       t))

(defun warm-restart--handler ()
  "The desktop handler restoring the current buffer, or nil."
  (or (and desktop-save-buffer (cdr (assq major-mode desktop-buffer-mode-handlers)))
      (and (warm-restart--gnosis-view-descriptor) #'warm-restart--gnosis-restore-view)))

(defun warm-restart--regenerable ()
  "Why the current buffer is a view rebuilt by its package, or nil."
  (cond ((warm-restart-unsaved-p) nil)
        ((warm-restart--form-p) "form; its package reopens it")
        ((cl-some (lambda (re) (string-match-p re (buffer-name))) warm-restart-regenerable-buffers)
         "generated buffer")
        ((stringp warm-restart-regenerable) warm-restart-regenerable)
        (warm-restart-regenerable "view; its package reopens it")))

(defun warm-restart--text-mode-p ()
  "Non-nil when the current buffer's mode is carried as text."
  (or (eq major-mode 'fundamental-mode) (apply #'derived-mode-p warm-restart-text-modes)))

(defun warm-restart--classify ()
  "The current buffer's (STRATEGY . REASON), or nil for an internal buffer.
STRATEGY is `blocked', `file', `text', `indirect', `handler' or `dropped'."
  (let ((blocker (warm-restart--blocker))
        (process (get-buffer-process (current-buffer)))
        (base (buffer-base-buffer))
        regenerable left-out)
    (cond
     (blocker (cons 'blocked blocker))
     ((setq left-out (warm-restart-kept-out-reason)) (cons 'dropped left-out))
     ((string-prefix-p " " (buffer-name)) nil)
     (base (cond ((memq (car (with-current-buffer base (warm-restart--classify))) '(file text))
                  (cons 'indirect (format "indirect buffer of %s" (buffer-name base))))
                 ((and (not (with-current-buffer base (warm-restart-kept-out-reason))) (warm-restart--text-at-risk-p))
                  (cons 'text (format "indirect buffer of %s, which is not carried: its text is carried apart" (buffer-name base))))
                 (t (cons 'dropped (format "indirect buffer of %s, which is not carried" (buffer-name base))))))
     ;; A view of a file, whose text is not the file's.
     ((and buffer-file-name (not (buffer-modified-p)) (warm-restart--handler))
      (cons 'handler (format "%s restores its file" major-mode)))
     (buffer-file-name (cons 'file (if (buffer-modified-p) "unsaved text carried" "visits a file")))
     ((warm-restart--handler) (cons 'handler (format "%s restores it" major-mode)))
     ((setq regenerable (warm-restart--regenerable)) (cons 'dropped regenerable))
     ((warm-restart--shell-mode-p major-mode) (cons 'text (format "transcript of %s, whose shell ends" major-mode)))
     (process (cons 'dropped (format "process %s ends: processes are not carried yet" (process-name process))))
     ((warm-restart--text-mode-p) (cons 'text (format "%s text" major-mode)))
     ((warm-restart-unsaved-p) (cons 'text (format "edited %s view carried as text" major-mode)))
     (t (cons 'dropped (format "%s view; reopen it" major-mode))))))

(defun warm-restart--processes ()
  "Each live process, which ends with this one: (:process NAME :type TYPE
:buffer NAME :query FLAG)."
  (cl-loop for process in (process-list)
           when (process-live-p process)
           collect (list :process (process-name process) :type (process-type process)
                         :buffer (and (process-buffer process) (buffer-name (process-buffer process)))
                         :query (and (process-query-on-exit-flag process) t))))

(defun warm-restart--entries (plan strategy)
  "PLAN's buffer entries of STRATEGY."
  (cl-remove-if-not (lambda (e) (eq (plist-get e :strategy) strategy)) (plist-get plan :buffers)))

(defun warm-restart--fresh-plan (plan)
  "PLAN as `warm-restart-fresh' trims it: the buffers a reset leaves out
are not in it, carried nor listed as lost.  A blocked buffer stays, so
a reset refuses as a restart does."
  (if (not warm-restart-fresh)
      plan
    (plist-put (copy-sequence plan) :buffers
               (cl-remove-if-not (lambda (e)
                                   (or (plist-get e :unsaved)
                                       (with-current-buffer (plist-get e :buffer) (warm-restart--text-at-risk-p))
                                       (memq (plist-get e :strategy) '(blocked handler))
                                       (and (eq warm-restart-fresh 'buffers)
                                            (memq (plist-get e :strategy) '(file indirect)))))
                                 (plist-get plan :buffers)))))

;;;; Capturing a buffer

(defun warm-restart--carried-string (string)
  "STRING with only the `warm-restart-buffer-properties' that are data,
each secret's characters starred (`warm-restart-redacted')."
  (let ((out (warm-restart-redacted string)))
    (dolist (prop warm-restart-buffer-properties)
      (let ((pos 0))
        (while (< pos (length string))
          (let ((value (get-text-property pos prop string))
                (next (next-single-property-change pos prop string (length string))))
            (when (and value (warm-restart--portable-p value)) (put-text-property pos next prop value out))
            (setq pos next)))))
    out))

(defun warm-restart--portable-undo (list)
  "Undo LIST as data: (ENTRIES . CUT), CUT non-nil when an entry that is
not data ended it there.  Marker adjustments are dropped: no marker
survives anyway."
  (if (eq list t)
      (cons t nil)
    (let (out cut)
      (catch 'stop
        (dolist (entry list)
          (pcase entry
            (`(,(pred markerp) . ,_) nil)
            (`(,(and (pred stringp) text) . ,(and (pred integerp) pos))
             (push (cons (warm-restart--carried-string text) pos) out))
            (_ (if (warm-restart--portable-p entry) (push entry out) (setq cut t) (throw 'stop nil))))))
      (cons (nreverse out) cut))))

(defun warm-restart--property-runs ()
  "Return the runs of `warm-restart-buffer-properties' in the buffer.
Each run is (PROP BEG END VALUE).
A unibyte buffer has none: its bytes are not typed text."
  (save-restriction
    (widen)
    (cl-loop for prop in (and enable-multibyte-characters warm-restart-buffer-properties)
             nconc (let ((pos (point-min)) runs)
                     (while (< pos (point-max))
                       (let ((value (get-text-property pos prop))
                             (next (next-single-property-change pos prop nil (point-max))))
                         (when (and value (warm-restart--portable-p value)) (push (list prop pos next value) runs))
                         (setq pos next)))
                     (nreverse runs)))))

(defun warm-restart--package-state ()
  "What the current buffer's package says is its data, none of it a setting:
\=(:locals ALIST :minor-modes MODES), nil unless the package made
`desktop-locals-to-save' local.  ALIST has the variables it added there
whose value is data, each secret's text starred (`warm-restart--strip'),
and MODES the enabled modes with a `desktop-minor-mode-handlers' entry."
  (when (local-variable-p 'desktop-locals-to-save)
    (list :locals (warm-restart--package-locals
                   (cl-loop for var in desktop-locals-to-save
                            for value = (and (local-variable-p var) (warm-restart--strip (symbol-value var) t))
                            when (and (local-variable-p var) (warm-restart--portable-p value))
                            collect (cons var value)))
          :minor-modes (cl-remove-if-not (lambda (mode) (assq mode desktop-minor-mode-handlers)) local-minor-modes))))

(defun warm-restart--common ()
  "Record live buffer state, keeping modes still waiting for first display:
until they run, the current mode and its package's data are temporary.
How the buffer behaves (its other minor modes, its settings) is not
recorded: the new session's init and mode hooks decide it."
  (let* ((pending (car (bound-and-true-p warm-restart--deferred)))
         (package (or pending (warm-restart--package-state))))
    (list :id (warm-restart--buffer-id) :name (buffer-name)
          :mode (if pending (plist-get pending :mode) major-mode)
          :directory default-directory :coding buffer-file-coding-system
          :point (point) :mark (mark t) :mark-active (and mark-active t)
          :mark-ring (mapcar #'marker-position (cl-remove-if-not #'marker-position mark-ring))
          :read-only buffer-read-only :uniquify (and (bound-and-true-p uniquify-managed) t)
          :narrowing (and (buffer-narrowed-p) (cons (point-min) (point-max)))
          :locals (plist-get package :locals) :minor-modes (plist-get package :minor-modes))))

(define-error 'warm-restart-secret "its text holds a secret")

(defun warm-restart--buffer-secret-p ()
  "Whether any part of the current buffer holds a secret, even if narrowed."
  (save-restriction
    (widen)
    (text-property-not-all (point-min) (point-max) 'romacs-secret nil)))

(defun warm-restart--add-blob (buffer blobs)
  "Add BUFFER to BLOBS, the cell (COUNT . BUFFERS), and return its index."
  (push buffer (cdr blobs))
  (1- (cl-incf (car blobs))))

(defun warm-restart--text-record (strategy blobs)
  "The record of the current buffer, carried by STRATEGY `file' or `text'.
Its text goes in the image when it is not the file's: push the buffer
onto BLOBS, a cell (COUNT . BUFFERS), and name its index."
  (let* ((bounded (romacs-checkpoint--bounded-undo
                   buffer-undo-list (and warm-restart-unattended romacs-checkpoint-undo-limit)))
         (undo (warm-restart--portable-undo (car bounded)))
         (carry (or (eq strategy 'text) (buffer-modified-p) (warm-restart--file-gone-p))))
    ;; Its text would go as it is, a secret's too, and its stars, would it
    ;; go starred, could come back in its file's buffer: a companion takes
    ;; it (`warm-restart--record-or-companion').
    (when (and carry (warm-restart--buffer-secret-p))
      (signal 'warm-restart-secret nil))
    (append (warm-restart--common)
            (list :strategy strategy :hash (buffer-hash) :size (buffer-size)
                  :modified (and (buffer-modified-p) t) :undo (car undo) :undo-cut (or (cdr bounded) (cdr undo))
                  :unibyte (not enable-multibyte-characters) :properties (warm-restart--property-runs))
            (and buffer-file-name
                 (list :file buffer-file-name :modtime (visited-file-modtime)))
            (and carry (list :blob (warm-restart--add-blob (current-buffer) blobs))))))

(defun warm-restart--unsaved-data ()
  "The current buffer's `warm-restart-unsaved-data-function' text, each
secret starred, or nil when it is blank."
  (when-let* ((text (and warm-restart-unsaved-data-function (funcall warm-restart-unsaved-data-function)))
              ((not (string-blank-p text))))
    (warm-restart--strip text t)))

(defun warm-restart--record (entry blobs)
  "The image record of plan ENTRY's buffer, or a `lost' entry when its data
is not portable."
  (with-current-buffer (plist-get entry :buffer)
    (pcase (plist-get entry :strategy)
      ((and (or 'file 'text) strategy) (warm-restart--text-record strategy blobs))
      ('indirect (append (warm-restart--common)
                         (list :strategy 'indirect
                               :base (with-current-buffer (buffer-base-buffer) (warm-restart--buffer-id)))))
      ('handler
       (let ((misc (cond ((functionp desktop-save-buffer)
                          (let ((desktop-dirname (warm-restart--directory)))
                            (warm-restart--strip (funcall desktop-save-buffer desktop-dirname) t)))
                         ((warm-restart--gnosis-view-descriptor)))))
         (if (warm-restart--portable-p misc)
             (append (warm-restart--common)
                     (list :strategy 'handler :misc misc :file buffer-file-name
                           :unsaved (warm-restart--unsaved-data)))
           (list :lost (buffer-name) :reason (format "%s data is not portable" major-mode))))))))

;;;; Capturing the session

(defun warm-restart--entry (buffer)
  "BUFFER's entry in a plan, or nil for an internal one."
  (with-current-buffer buffer
    (when-let* ((class (warm-restart--classify)))
      (list :name (buffer-name) :strategy (car class) :reason (cdr class)
            :modified (and (buffer-modified-p) t) :unsaved (warm-restart-unsaved-p) :buffer buffer))))

(defun warm-restart--file-gone-p ()
  "Whether the visited file is gone, or may be: its existence could not be
checked.  Unattended (`warm-restart-unattended'), another host's is not
asked about."
  (and buffer-file-name
       (not (and warm-restart-unattended (find-file-name-handler buffer-file-name 'file-exists-p)))
       (condition-case nil (not (file-exists-p buffer-file-name)) (error t))))

(defun warm-restart--text-at-risk-p ()
  "Whether the current buffer's text is nowhere else: typed and not saved
\(`warm-restart-unsaved-p'), or a file's whose file is gone
\(`warm-restart--file-gone-p')."
  (or (warm-restart-unsaved-p) (warm-restart--file-gone-p)))

(defun warm-restart--failure (condition)
  "CONDITION as an image or a refusal may name it: its kind's message,
never its data, which may hold the text it failed on, a secret too."
  (format "%s" (or (get (car condition) 'error-message) (car condition))))

(defvar warm-restart--staging nil
  "During a write, a cell whose car lists the staging buffers made for its
blobs (`warm-restart--starred-copy'), killed once it is written.")

(defun warm-restart--starred-copy (buffer)
  "A staging buffer holding BUFFER's whole text, each secret's characters
starred one for one (`warm-restart-redacted')."
  (let ((stage (generate-new-buffer " *warm-restart staged*" t))
        (text (with-current-buffer buffer (save-restriction (widen) (buffer-string)))))
    (when warm-restart--staging (push stage (car warm-restart--staging)))
    (with-current-buffer stage
      (set-buffer-multibyte (buffer-local-value 'enable-multibyte-characters buffer))
      (insert (warm-restart-redacted text)))
    stage))

(defun warm-restart--companion (buffer label header blobs)
  "A text record carrying BUFFER's whole text under BUFFER's id, so what
pointed to BUFFER points to it: \"NAME (LABEL)\" in `fundamental-mode',
HEADER its header line, visiting no file, so any reader, an older one
included, brings it back as plain text.  Text holding a secret goes as
a starred copy (`warm-restart--starred-copy'); BUFFER itself is the blob
otherwise.  The blob is taken in BLOBS once the record is whole."
  (let* ((secret (with-current-buffer buffer (warm-restart--buffer-secret-p)))
         (blob (if secret (warm-restart--starred-copy buffer) buffer))
         (record (with-current-buffer blob
                   (list :id (with-current-buffer buffer (warm-restart--buffer-id))
                         :name (format "%s (%s)" (buffer-name buffer) label) :companion (buffer-name buffer)
                         :strategy 'text :mode 'fundamental-mode
                         :directory (buffer-local-value 'default-directory buffer)
                         :point (with-current-buffer buffer (point))
                         :hash (buffer-hash) :size (buffer-size) :unibyte (not enable-multibyte-characters)
                         :modified t :read-only nil
                         :locals (list (cons 'header-line-format header))))))
    (plist-put record :blob (warm-restart--add-blob blob blobs))))

(defun warm-restart--companion-why (strategy)
  "Why the current buffer, planned as STRATEGY, goes as a companion
\(`warm-restart--companion'), as (LABEL . HEADER), or nil: a shell's
transcript, whose input boundary no restored buffer knows, or an
indirect buffer whose base is not carried."
  (when (memq strategy '(file text))
    (cond ((warm-restart--shell-mode-p major-mode)
           (cons "transcript" (warm-restart--transcript-header major-mode)))
          ((buffer-base-buffer)
           (cons "carried text" (format "Text of %s, whose base buffer %s is not carried"
                                        (buffer-name) (buffer-name (buffer-base-buffer))))))))

(defun warm-restart--record-or-companion (entry blobs)
  "ENTRY's record, or a companion carrying its buffer's whole text
\(`warm-restart--companion'): when `warm-restart--companion-why' says
why, when the text the record would carry holds a secret
\(`warm-restart-secret'), or when the record cannot be made or its
handler's data is not portable while the text is at risk
\(`warm-restart--text-at-risk-p').  An
indirect buffer of a companion's buffer is left out: its text goes with
it.  A failed capture with no text at risk is a lost entry, marked so
the restore names it.  Signal `warm-restart-blocked' only when text at
risk cannot be carried even so: one buffer never stops the image
otherwise, and text at risk is never lost quietly."
  (let* ((buffer (plist-get entry :buffer)) (base (buffer-base-buffer buffer))
         (why (with-current-buffer buffer (warm-restart--companion-why (plist-get entry :strategy))))
         (failed nil) (count (car blobs)) (taken (cdr blobs))
         (companion (lambda (label header)
                      (condition-case err (warm-restart--companion buffer label header blobs)
                        (error (signal 'warm-restart-blocked
                                       (list (format "%s: cannot be saved, nor its text: %s"
                                                     (plist-get entry :name) (warm-restart--failure err)))))))))
    (cond
     (why (funcall companion (car why) (cdr why)))
     ((and base (eq (plist-get entry :strategy) 'indirect)
           (with-current-buffer base (warm-restart--companion-why (car (warm-restart--classify)))))
      (list :lost (plist-get entry :name) :reason (format "its text is carried with %s's" (buffer-name base))))
     (t
      (let ((record (condition-case err (warm-restart--record entry blobs)
                      (warm-restart-secret
                       (setq failed 'secret)
                       nil)
                      (error (setq failed (warm-restart--failure err))
                             ;; Text it took before it failed is never written.
                             (setcar blobs count) (setcdr blobs taken)
                             nil))))
        (cond ((and record (not (plist-member record :lost))) record)
              ;; Text the record would carry holds a secret: it goes starred.
              ((eq failed 'secret)
               (funcall companion "carried text" (format "Text of %s, its secrets starred" (plist-get entry :name))))
              ((not (with-current-buffer buffer (warm-restart--text-at-risk-p)))
               (append (or record (list :lost (plist-get entry :name) :reason (format "cannot be saved: %s" failed)))
                       (list :failed t)))
              (t (funcall companion "carried text"
                          (format "Text carried from %s, whose own record could not be saved: %s"
                                  (plist-get entry :name) (or failed (plist-get record :reason)))))))))))

(defun warm-restart--based (records)
  "RECORDS with each indirect one whose base none of them is a lost entry:
an image names no base it lacks.  Its base was left out with no text at
risk, and it shares that text."
  (let ((ids (cl-loop for r in records unless (plist-member r :lost) collect (plist-get r :id))))
    (mapcar (lambda (r)
              (if (and (eq (plist-get r :strategy) 'indirect) (not (member (plist-get r :base) ids)))
                  (list :lost (plist-get r :name) :reason "its base buffer could not be saved")
                r))
            records)))

(defun warm-restart--name-companions (records)
  "RECORDS with each companion's (`warm-restart--companion') name made
free of every other record's and of every buffer's a companion carries,
and the renames of the windows that showed those buffers, as (RECORDS
. RENAMES)."
  (let ((taken (make-hash-table :test #'equal)) renames)
    (dolist (record records) (puthash (or (plist-get record :companion) (plist-get record :name)) t taken))
    (cons (mapcar (lambda (record)
                    (if (not (plist-get record :companion))
                        record
                      (let ((name (warm-restart--free-name (plist-get record :name) (lambda (n) (gethash n taken)))))
                        (puthash name t taken)
                        (push (cons (plist-get record :companion) name) renames)
                        (plist-put (copy-sequence record) :name name))))
                  records)
          renames)))

;; A record is printed on its own, so one that stands for an unchanged
;; buffer needs no second printing (romacs-checkpoint-write.el).
(cl-defstruct (warm-restart--captured (:constructor warm-restart--captured (record text blob)))
  "A buffer's RECORD, without its `:blob'; TEXT, that printed; and BLOB,
the buffer holding the text it carries, or nil."
  record text blob)

(defun warm-restart--capture (entry)
  "Plan ENTRY's buffer captured.  An edited file's record says which file
on disk its buffer read (`romacs-checkpoint--disk-meta')."
  (let* ((blobs (cons 0 nil))
         (record (warm-restart--record-or-companion entry blobs))
         (record (if (cdr blobs)
                     (with-current-buffer (plist-get entry :buffer) (romacs-checkpoint--disk-meta record))
                   record))
         (record (cl-loop for (key value) on record by #'cddr unless (eq key :blob) append (list key value))))
    (warm-restart--captured record (warm-restart--print record) (cadr blobs))))

(defun warm-restart--named (captured)
  "CAPTURED with its records named and based for one image, those of no
buffer apart: (CAPTURED LOST-RECORDS RENAMES)."
  (pcase-let* ((`(,records . ,renames)
                (warm-restart--name-companions (mapcar #'warm-restart--captured-record captured)))
               (kept nil) (lost nil))
    (cl-loop for one in captured for record in (warm-restart--based records)
             do (cond ((plist-member record :lost) (push record lost))
                      ((eq record (warm-restart--captured-record one)) (push one kept))
                      (t (push (warm-restart--captured record (warm-restart--print record)
                                                       (warm-restart--captured-blob one))
                               kept))))
    (list (nreverse kept) (nreverse lost) renames)))

(defun warm-restart--joined (one index)
  "Captured ONE's printed record, naming its text as blob INDEX."
  (let ((text (warm-restart--captured-text one)))
    (if (warm-restart--captured-blob one) (format "%s :blob %d)" (substring text 0 -1) index) text)))

(defun warm-restart--image (captured assemble)
  "The image of CAPTURED as (TEXT BUFFERS RECORDS): its form printed, the
buffers holding its blobs, and the records in it.  ASSEMBLE gives the rest
of the form, called with the records of no buffer and the windows' renames."
  (pcase-let* ((`(,kept ,lost ,renames) (warm-restart--named captured)) (index -1))
    (list (concat "(:buffers ("
                  (mapconcat (lambda (one) (warm-restart--joined one (if (warm-restart--captured-blob one) (cl-incf index) index)))
                             kept " ")
                  ") " (substring (warm-restart--print (funcall assemble lost renames)) 1))
          (delq nil (mapcar #'warm-restart--captured-blob kept))
          (mapcar #'warm-restart--captured-record kept))))

(defun warm-restart--write-image (file image head &optional background)
  "Write IMAGE (`warm-restart--image') to FILE, HEAD, a plist, in its form:
its size, or with BACKGROUND a ticket (`romacs--session-image-settle')."
  (romacs--session-image-write
   file (concat (substring (car image) 0 -1) " " (substring (warm-restart--print head) 1)) (nth 1 image) background))

(defun warm-restart--with-staging (function)
  "Call FUNCTION, then kill the staging buffers made in it
\(`warm-restart--staging'), also when it fails."
  (declare (indent 0))
  (let ((warm-restart--staging (list nil)))
    (unwind-protect (funcall function) (mapc #'kill-buffer (car warm-restart--staging)))))

;;;; The rest of a session

(defun warm-restart--register (value)
  "Register VALUE as data: a position becomes (file-query FILE POS) in a
file's buffer or (warm-restart-position ID POS) in another carried one.
nil when it cannot be carried, or is a secret."
  (cond ((warm-restart--secret-p value) nil)
        ((markerp value)
         (let ((buffer (marker-buffer value)))
           (cond ((null buffer) nil)
                 ((buffer-file-name buffer) (list 'file-query (buffer-file-name buffer) (marker-position value)))
                 (t (list 'warm-restart-position (with-current-buffer buffer (warm-restart--buffer-id))
                          (marker-position value))))))
        (t (let ((value (warm-restart--strip value))) (and (warm-restart--portable-p value) value)))))

(defun warm-restart--globals ()
  "The session-wide part of an image, and what of it is lost.
The kill ring's secrets (`warm-restart--secret-p') are left out."
  (let ((registers (mapcar (lambda (cell) (cons (car cell) (warm-restart--register (cdr cell)))) register-alist))
        (kills (seq-remove #'warm-restart--secret-p kill-ring)))
    (list :kill-ring (mapcar #'substring-no-properties kills)
          :yank-index (- (length kills) (length (seq-remove #'warm-restart--secret-p kill-ring-yank-pointer)))
          :registers (cl-remove-if-not #'cdr registers)
          :lost (cl-loop for (char . value) in registers unless value
                         collect (list :register char :reason "not data")))))

(defun warm-restart--omissions (plan records globals)
  "List what PLAN, RECORDS and GLOBALS leave out of the image."
  (append (cl-loop for entry in (plist-get plan :buffers)
                   when (eq (plist-get entry :strategy) 'dropped)
                   collect (append (list :buffer (plist-get entry :name) :reason (plist-get entry :reason))
                                   (and (plist-get entry :unsaved) (list :unsaved t))))
          (cl-loop for record in records when (plist-member record :lost)
                   collect (append (list :buffer (plist-get record :lost) :reason (plist-get record :reason))
                                   (and (plist-get record :failed) (list :failed t))))
          (mapcar (lambda (process) (append process (list :reason "ends with this process")))
                  (plist-get plan :processes))
          (plist-get globals :lost)))

(defun warm-restart--session (plan lost renames)
  "What PLAN's session image holds besides its buffers, LOST the records of
those it could not hold and RENAMES what their windows show instead.  An
unattended one (`warm-restart-unattended') has no kill ring or registers,
where a password copied elsewhere may be, and its parts are `:left-parts',
which no successor takes."
  (let ((globals (unless (or warm-restart-fresh warm-restart-unattended) (warm-restart--globals))))
    (append (list :frames (and (not (eq warm-restart-fresh 'unsaved))
                               (warm-restart--renamed-in (warm-restart--frames) renames))
                  (if warm-restart-unattended :left-parts :parts) (and (not warm-restart-fresh) (warm-restart--parts))
                  :lost (warm-restart--omissions plan lost globals))
            (cl-loop for (key value) on globals by #'cddr
                     unless (eq key :lost) append (list key value)))))

(defun warm-restart--head ()
  "What says which session wrote an image, how and when."
  (list :schema warm-restart--schema :pid (emacs-pid) :created (format-time-string "%FT%T%z")
        :transcripts t :emacs-version emacs-version
        :checkpoint (append (romacs-checkpoint--meta) (unless warm-restart-unattended '(:handover t)))))

(provide 'warm-restart-capture)
;;; warm-restart-capture.el ends here
