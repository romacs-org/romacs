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

(declare-function romacs--session-image-write "session_image.rs" (file form buffers))

(defvar uniquify-managed)
(declare-function uniquify-buffer-base-name "uniquify" ())
(defvar warm-restart--deferred)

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

(defcustom warm-restart-text-modes '(text-mode prog-mode romacs-tutorial-mode)
  "Mode families whose buffers without a file are carried as text, besides
`fundamental-mode' itself."
  :group 'warm-restart
  :type '(repeat symbol))

;;;; Classifying buffers

(defvar warm-restart--asked nil
  "What packages said, while `warm-restart--look' looks without asking them:
a table by buffer of (BLOCKER . UNSAVED).")

(defun warm-restart--blocker ()
  "Why the current buffer cannot be handed over now, or nil."
  (if warm-restart--asked
      (car (gethash (current-buffer) warm-restart--asked))
    (run-hook-with-args-until-success 'warm-restart-blocker-functions)))

(defun warm-restart--view-reason ()
  "Why the current buffer is a view its package rebuilds, or nil."
  (cond ((cl-some (lambda (re) (string-match-p re (buffer-name))) warm-restart-regenerable-buffers)
         "generated buffer")
        ((stringp warm-restart-regenerable) warm-restart-regenerable)
        (warm-restart-regenerable "view; its package reopens it")))

(defun warm-restart--text-mode-p ()
  "Non-nil when the current buffer's mode is carried as text."
  (or (eq major-mode 'fundamental-mode) (apply #'derived-mode-p warm-restart-text-modes)))

(defun warm-restart-unsaved-p ()
  "Non-nil when the current buffer holds unsaved text someone typed: a
modified file buffer, or a modified writable buffer.  One made read-only
since, by \\[read-only-mode] or by a package that waits on what was typed,
is one still when its mode is one text is typed in
\(`warm-restart--text-mode-p') and no package says it rebuilds it
\(`warm-restart--view-reason').  Not another read-only view (a mail
search, the agent board), which its package fills.  A process's buffer
only in a comint mode, whose process mark ends the output: when text
follows the mark (narrowing aside), input typed and not yet sent, or when
the mark is not placed."
  (and (buffer-modified-p)
       (or buffer-file-name
           (and (or (not buffer-read-only)
                    (and (warm-restart--text-mode-p) (not (warm-restart--view-reason))))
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
  "Why the current buffer is a view, holding no unsaved text, or nil."
  (and (not (warm-restart-unsaved-p)) (warm-restart--view-reason)))

(defun warm-restart--classify ()
  "The current buffer's (STRATEGY . REASON), or nil for an internal buffer.
STRATEGY is `blocked', `file', `text', `indirect', `handler' or `dropped'."
  (let ((blocker (warm-restart--blocker))
        (process (get-buffer-process (current-buffer)))
        (base (buffer-base-buffer))
        regenerable left-out)
    (cond
     (blocker (cons 'blocked blocker))
     ((string-prefix-p " " (buffer-name)) nil)
     ((setq left-out (warm-restart-kept-out-reason)) (cons 'dropped left-out))
     (base (cond ((memq (car (with-current-buffer base (warm-restart--classify))) '(file text))
                  (cons 'indirect (format "indirect buffer of %s" (buffer-name base))))
                 ((and (not (with-current-buffer base (warm-restart-kept-out-reason))) (warm-restart--text-at-risk-p))
                  (cons 'text (format "indirect buffer of %s, which is not carried: its text is carried apart" (buffer-name base))))
                 (t (cons 'dropped (format "indirect buffer of %s, which is not carried" (buffer-name base))))))
     ;; A member's synthetic name selects its mode.  Without its live
     ;; parent and descriptor it is never a path we can visit or write.
     ((bound-and-true-p tar-superior-buffer) (cons 'text "archive member carried separately"))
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
                                   (warm-restart--while-live
                                    (plist-get e :buffer)
                                    (lambda (buffer)
                                      (or (plist-get e :unsaved)
                                          (with-current-buffer buffer (warm-restart--text-at-risk-p))
                                          (memq (plist-get e :strategy) '(blocked handler))
                                          (and (eq warm-restart-fresh 'buffers)
                                               (memq (plist-get e :strategy) '(file indirect)))))))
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
            (when (and value (warm-restart--portable-p value))
              (put-text-property pos next prop value out))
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
            ;; Most are where text went in: nothing to look into.
            (`(,(pred integerp) . ,(pred integerp)) (push entry out))
            (_ (if (warm-restart--portable-p entry) (push entry out)
                 (setq cut t) (throw 'stop nil))))))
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
                         (when (and value (warm-restart--portable-p value))
                           (push (list prop pos next value) runs))
                         (setq pos next)))
                     (nreverse runs)))))

(defun warm-restart--package-state ()
  "What the current buffer's package says is its data, none of it a setting:
\=(:locals ALIST :minor-modes MODES), nil unless the package made
`desktop-locals-to-save' local.  ALIST has the variables it added there
whose value is data, and MODES the enabled modes with a
`desktop-minor-mode-handlers' entry."
  (when (local-variable-p 'desktop-locals-to-save)
    (list :locals (warm-restart--package-locals
                   (cl-loop for var in desktop-locals-to-save
                            for value = (and (local-variable-p var) (symbol-value var))
                            when (and (local-variable-p var) (warm-restart--portable-p value))
                            collect (cons var value)))
          :minor-modes (cl-remove-if-not (lambda (mode) (assq mode desktop-minor-mode-handlers)) local-minor-modes))))

(defun warm-restart--named-by-file-p ()
  "Whether uniquify names the current buffer after its file, and not after
a name the buffer was given since, as a sent message's is."
  (and buffer-file-name (bound-and-true-p uniquify-managed)
       (equal (uniquify-buffer-base-name) (file-name-nondirectory buffer-file-name))))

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
          :coding-explicit buffer-file-coding-system-explicit
          :point (point) :mark (mark t) :mark-active (and mark-active t)
          :mark-ring (mapcar #'marker-position (cl-remove-if-not #'marker-position mark-ring))
          :read-only buffer-read-only :uniquify (warm-restart--named-by-file-p)
          :narrowing (and (buffer-narrowed-p) (cons (point-min) (point-max)))
          :locals (plist-get package :locals) :minor-modes (plist-get package :minor-modes))))

(define-error 'warm-restart-secret "its text holds a secret")

(defun warm-restart--buffer-secret-p ()
  "Whether any part of the current buffer holds a secret, even if narrowed."
  (save-restriction
    (widen)
    (romacs-secret-in (point-min) (point-max))))

(defun warm-restart--tick ()
  "A number the current buffer has no more once its text changed, or once
text of it was marked a secret."
  (if (warm-restart--buffer-secret-p) (buffer-modified-tick) (buffer-chars-modified-tick)))

(defun warm-restart--add-blob (buffer blobs)
  "Add BUFFER to BLOBS, the cell (COUNT . BUFFERS), and return its index."
  (push buffer (cdr blobs))
  (1- (cl-incf (car blobs))))

;; A path pasted from a decrypted buffer is marked `romacs-secret', and
;; starred it would name no file.
(defun warm-restart--file-name (&optional buffer)
  "The file BUFFER, the current one by default, visits, as an image names
it: never starred.  nil when it visits none."
  (when-let* ((file (buffer-file-name buffer))) (substring-no-properties file)))

(defun warm-restart--file-gone-p ()
  "Whether the visited file is gone, or may be: its existence could not be
checked.  A remote file counts as there: asking its host could hold the
restart, and let others edit the session while it is captured."
  (when-let* ((file buffer-file-name) ((not (file-remote-p file))))
    (warm-restart-locally
      (condition-case nil (not (file-exists-p file)) (error t)))))

(defun warm-restart--text-record (strategy blobs)
  "The record of the current buffer, carried by STRATEGY `file' or `text'.
Its text goes in the image when it is not the file's: push the buffer
onto BLOBS, a cell (COUNT . BUFFERS), and name its index."
  (let ((carry (or (eq strategy 'text) (buffer-modified-p) (warm-restart--file-gone-p)))
        (payload (and (bound-and-true-p tar-archive-from-tar) (bound-and-true-p archive-proper-file-start))))
    ;; Archive mode prepends its listing.  A detached member has no file
    ;; for that mode to visit, so carry the payload as standalone bytes.
    (append (if payload
                (list :id (warm-restart--buffer-id) :name (buffer-name) :directory default-directory
                      :mode 'fundamental-mode :point 1 :coding 'no-conversion)
              (warm-restart--common))
            (list :strategy strategy :modified (and (buffer-modified-p) t) :typed (warm-restart-unsaved-p))
            (and (eq strategy 'file) buffer-file-name
                 (list :file (warm-restart--file-name) :modtime (visited-file-modtime)))
            (and (or (bound-and-true-p tar-superior-buffer) (bound-and-true-p warm-restart--member)) '(:member t))
            (and (or files--contents-buffer (plist-get (car (bound-and-true-p warm-restart--deferred)) :file-view))
                 '(:file-view t))
            (with-current-buffer (if payload (warm-restart--starred-copy (current-buffer) payload)
                                   (warm-restart--contents))
              (when (and carry (warm-restart--buffer-secret-p)) (signal 'warm-restart-secret nil))
              (let ((undo (warm-restart--portable-undo buffer-undo-list)))
                (append (warm-restart--identity)
                        (list :undo (car undo) :undo-cut (cdr undo) :properties (warm-restart--property-runs))
                        (and carry (list :blob (warm-restart--add-blob (current-buffer) blobs)))))))))

(defun warm-restart--unsaved-data ()
  "The current buffer's `warm-restart-unsaved-data-function' text, each
secret starred, or nil when it is blank."
  (when-let* ((text (and warm-restart-unsaved-data-function (funcall warm-restart-unsaved-data-function)))
              ((not (string-blank-p text))))
    (if (warm-restart--secret-p text) (warm-restart-redacted text) text)))

(defun warm-restart--handler-data ()
  "What the current view's package saves of it, each secret starred.  This
calls the package."
  (cond ((functionp desktop-save-buffer)
         ;; A remote directory comes back unread (`dired--unread-buffer').
         (let ((desktop-dirname (warm-restart--directory)) (desktop-files-not-to-save nil))
           (warm-restart--strip (funcall desktop-save-buffer desktop-dirname) t)))
        ((warm-restart--gnosis-view-descriptor))))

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
       (let ((misc (warm-restart--handler-data)))
         (if (warm-restart--portable-p misc)
             (append (warm-restart--common)
                     (list :strategy 'handler :misc misc :file (warm-restart--file-name)
                           :unsaved (warm-restart--unsaved-data)))
           (list :lost (buffer-name) :reason (format "%s data is not portable" major-mode))))))))

;;;; Capturing the session

(defun warm-restart--while-live (buffer function)
  "What FUNCTION gives, called with BUFFER, or nil once BUFFER is dead.
Asking a package or a file can wait, and another turn kill BUFFER before
or meanwhile: what FUNCTION made of it then, an error too, says nothing.
A live buffer's error is signaled."
  (when (buffer-live-p buffer)
    (let ((value (condition-case err (funcall function buffer)
                   (error (when (buffer-live-p buffer) (signal (car err) (cdr err)))))))
      (and (buffer-live-p buffer) value))))

(defun warm-restart--in-each-buffer (function)
  "What FUNCTION gives, called in each buffer that lives through it, nils
aside (`warm-restart--while-live')."
  (cl-loop for buffer in (buffer-list)
           for value = (warm-restart--while-live buffer (lambda (buffer) (with-current-buffer buffer (funcall function))))
           when value collect value))

(defun warm-restart--text-at-risk-p ()
  "Whether the current buffer's text is nowhere else: typed and not saved
\(`warm-restart-unsaved-p'), or a file's whose file is gone
\(`warm-restart--file-gone-p')."
  (or (warm-restart-unsaved-p) (warm-restart--file-gone-p)))

(defun warm-restart--secret-spans ()
  "The ranges that would be starred, independent of display properties."
  (save-restriction
    (widen)
    (let ((end (point-min)) start spans char-property-alias-alist default-text-properties)
      (while (setq start (romacs-secret-in end (point-max)))
        (setq end (or (text-property-any start (point-max) 'romacs-secret nil) (point-max)))
        (push (cons start end) spans))
      spans)))

(defun warm-restart--text-loss (strategy)
  "What STRATEGY loses of the current buffer's unsaved text, or nil.
Ask once for shared text, through the base when it reports the risk.
A handler carries its own data, not the text of the view."
  (let* ((base (buffer-base-buffer))
         (shared (and base (eq strategy 'dropped)
                      (not (string-prefix-p " " (buffer-name base)))
                      (with-current-buffer base (warm-restart--text-at-risk-p))))
         (source (warm-restart--contents))
         (spans (and (memq strategy '(file text))
                     (with-current-buffer source (warm-restart--secret-spans)))))
    (when (and (not shared) (or spans (eq strategy 'dropped)) (warm-restart--text-at-risk-p))
      (list :name (buffer-name) :buffer (current-buffer)
            :reason (if spans "unsaved secrets replaced by *" "unsaved text left out")
            :tick (buffer-chars-modified-tick source) :spans spans))))

(defun warm-restart--losses (plan approved)
  "Text PLAN would lose without approval for this buffer and this edit."
  (cl-loop for entry in (plist-get plan :buffers)
           for loss = (warm-restart--while-live
                       (plist-get entry :buffer)
                       (lambda (buffer)
                         (with-current-buffer buffer (warm-restart--text-loss (plist-get entry :strategy)))))
           when (and loss (not (member loss approved))) collect loss))

(defun warm-restart--failure (condition)
  "CONDITION as an image or a refusal may name it: its kind's message,
never its data, which may hold the text it failed on, a secret too."
  (format "%s" (or (get (car condition) 'error-message) (car condition))))

(defvar warm-restart--staging nil
  "During a write, a cell whose car lists the staging buffers made for its
blobs (`warm-restart--starred-copy'), killed once it is written.")

(defun warm-restart--starred-copy (buffer &optional payload)
  "Stage BUFFER's text with secrets starred by `warm-restart-redacted'.
With PAYLOAD, take only the bytes from that position onwards."
  (let ((text (with-current-buffer buffer
                (save-restriction
                  (widen)
                  (warm-restart-redacted (buffer-substring (or payload (point-min)) (point-max))))))
        (stage (generate-new-buffer " *warm-restart staged*" t)))
    (when warm-restart--staging (push stage (car warm-restart--staging)))
    (with-current-buffer stage
      (buffer-disable-undo)
      (set-buffer-multibyte (and (not payload) (buffer-local-value 'enable-multibyte-characters buffer)))
      (insert (if payload (encode-coding-string text 'no-conversion) text)))
    stage))

(defun warm-restart--companion (buffer label header blobs)
  "A text record carrying BUFFER's whole text under BUFFER's id, so what
pointed to BUFFER points to it: \"NAME (LABEL)\" in `fundamental-mode',
HEADER its header line, visiting no file, so any reader, an older one
included, brings it back as plain text.  Text holding a secret goes as
a starred copy (`warm-restart--starred-copy'); BUFFER itself is the blob
otherwise.  A shell's names its mode, as `warm-restart--inert-record'
does.  The blob is taken in BLOBS once the record is whole."
  (let* ((source (with-current-buffer buffer (warm-restart--contents)))
         (secret (with-current-buffer source (warm-restart--buffer-secret-p)))
         (blob (if secret (warm-restart--starred-copy source) source))
         (record (with-current-buffer blob
                   (list :id (with-current-buffer buffer (warm-restart--buffer-id))
                         :name (format "%s (%s)" (buffer-name buffer) label) :companion (buffer-name buffer)
                         :strategy 'text :mode 'fundamental-mode
                         :transcript-of (with-current-buffer buffer
                                          (and (warm-restart--shell-mode-p major-mode) major-mode))
                         :directory (buffer-local-value 'default-directory buffer)
                         :point (with-current-buffer buffer (point))
                         :hash (warm-restart--text-hash) :size (buffer-size) :unibyte (not enable-multibyte-characters)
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

(defun warm-restart--ask ()
  "What the packages of every buffer say of it (`warm-restart--asked'): why
it is blocked, then what each view has unsaved, which is only read."
  (let ((asked (make-hash-table :test #'eq)))
    (warm-restart--in-each-buffer
     (lambda () (puthash (current-buffer) (list (warm-restart--blocker)) asked)))
    (warm-restart--in-each-buffer
     (lambda ()
       (when (warm-restart--handler)
         (setcdr (or (gethash (current-buffer) asked) (puthash (current-buffer) (list nil) asked))
                 (ignore-errors (warm-restart--unsaved-data))))))
    asked))

(defun warm-restart--look (planner)
  "The plan PLANNER makes now, and what an image of it has to be true to, as
\(PLAN . SEEN): each buffer's entry, what its view has unsaved, and its
text's tick, its file gone.  Packages are asked first and not after."
  (let* ((warm-restart--asked (warm-restart--ask)) (plan (funcall planner)))
    (cons plan (cl-loop for entry in (plist-get plan :buffers) for buffer = (plist-get entry :buffer)
                        collect (list entry (cdr (gethash buffer warm-restart--asked))
                                      (and (memq (plist-get entry :strategy) '(file text indirect)) (buffer-live-p buffer)
                                           (with-current-buffer buffer (cons (warm-restart--tick) (warm-restart--file-gone-p)))))))))

(defun warm-restart--held-in (form seen)
  "What texts image FORM, true to SEEN (`warm-restart--look'), holds: each
one's buffer id and tick, a clone's when its base's record has the text,
and what each view had unsaved with its buffer's id."
  (let* ((records (plist-get form :buffers))
         (texts (cl-loop for r in records when (plist-get r :blob) collect (plist-get r :id)))
         (ids (cl-loop for r in records when (member (or (plist-get r :base) (plist-get r :id)) texts)
                       collect (plist-get r :id))))
    (append (cl-loop for (entry _ text) in seen
                     for id = (and text (warm-restart--while-live (plist-get entry :buffer)
                                                                (lambda (b) (with-current-buffer b (warm-restart--buffer-id)))))
                     when (member id ids) collect (list id (car text)))
            (cl-loop for r in records when (plist-get r :unsaved) collect (list (plist-get r :id) (plist-get r :unsaved))))))

(defun warm-restart--unheld-views (held)
  "Plan entries of the views whose package has something unsaved that HELD
\(`warm-restart--held-in') lacks, a chat's draft typed since."
  (warm-restart--in-each-buffer
   (lambda ()
     (let ((buffer (current-buffer)) (name (buffer-name)))
       (when-let* (((eq (car (warm-restart--classify)) 'handler)) ; one with text of its own goes as that
                   (data (ignore-errors (warm-restart--unsaved-data)))
                   ((not (member (list (warm-restart--buffer-id) data) held))))
         (list :name name :strategy 'handler :reason "typed since the image" :unsaved t :buffer buffer))))))

(defun warm-restart--write-records (file entries capture assemble &optional true-p)
  "Have ENTRIES written to FILE: (FORM . TICKET), the image form and what
`romacs--session-image-settle' tells its end by.  TRUE-P, called once no
package has a say any more, tells whether FORM is true still: nothing is
written when it is not, and the value is nil.
CAPTURE takes a plan entry and the blob list.  ASSEMBLE takes the
resulting records and window renames.  Both session images and idle
checkpoints discard temporary copies even when a write fails."
  (let ((blobs (cons 0 nil))
        (warm-restart--staging (list nil)))
    (unwind-protect
        (let* ((records (cl-loop for entry in entries ; TRUE-P finds one killed meanwhile gone
                                 for record = (warm-restart--while-live (plist-get entry :buffer)
                                                                        (lambda (_) (funcall capture entry blobs)))
                                 when record collect record))
               (named (warm-restart--name-companions records))
               (form (funcall assemble (warm-restart--based (car named)) (cdr named))))
          (when (or (null true-p) (funcall true-p))
            (when-let* ((why (warm-restart--invalid form (make-vector (car blobs) nil)))) (error "Image not written: %s" why))
            (cons form (romacs--session-image-write file (warm-restart--print form) (nreverse (cdr blobs))))))
      (mapc #'kill-buffer (car warm-restart--staging)))))

(provide 'warm-restart-capture)
;;; warm-restart-capture.el ends here
