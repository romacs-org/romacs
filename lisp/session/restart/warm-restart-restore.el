;;; warm-restart-restore.el --- Apply a session image and report recovery  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Derived from warm-restart.el (a GNU Emacs package for the same hand-off
;; between two Emacs processes) by Thanos Apollo, version 0.4.1.

;;; Commentary:
;; Apply the image in stages and account for each recovered buffer.
;; See warm-restart-buffer.el for the work on a single record.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'warm-restart-image)
(require 'warm-restart-paths)
(require 'warm-restart-buffer)
(require 'warm-restart-text)
(require 'warm-restart-windows)
(require 'romacs-checkpoint)

(declare-function warm-restart-unsaved-p "warm-restart-capture" ())
(declare-function romacs-startup-progress "animate.rs" (stage &optional label state))

(declare-function romacs-usage-log-event "romacs-usage-log" (event))
(declare-function romacs-keeper-attached-p "romacs-keeper")
(declare-function romacs-keeper-close-orphans "romacs-keeper")

(defvar warm-restart--operation nil
  "The session handover in progress, `restore' or `restart', across turns.")

(defvar warm-restart-windows-awaited nil
  "Non-nil from a start's `--restore' until its windows are laid out or the
restore ends.  The host (romacs-vm-gui prompt/discard.rs) keeps the launch
screen meanwhile, up to ten seconds, and drops what is typed.")

(defun warm-restart--obstacle ()
  "Return the reason another handover must wait, or nil."
  (pcase warm-restart--operation
    ('restore "a session restore is in progress")
    ('restart "a restart is in progress")))

(defun warm-restart--begin (operation)
  "Claim the session for OPERATION before any hook or timer can run."
  (when-let* ((reason (warm-restart--obstacle)))
    (user-error "Cannot %s now: %s" operation reason))
  (setq warm-restart--operation operation))

(defvar warm-restart--steps nil
  "What the restore from the command loop spent, newest first: per part
(:part READER :seconds S), per record (:name NAME :mode MODE :wait W
:seconds S), W how long it waited for its turn after the step before.")

(defvar warm-restart--step-end nil
  "When the restore's last step ended, as `float-time'; nil when no
restore from the command loop is running.")

(defun warm-restart--timed (entry start)
  "Note ENTRY, a step begun at START, in `warm-restart--steps', while a
restore from the command loop runs."
  (when warm-restart--step-end
    (let ((now (float-time)))
      (push (append entry (list :wait (- start warm-restart--step-end) :seconds (- now start)))
            warm-restart--steps)
      (setq warm-restart--step-end now))))

(defun warm-restart--log-event (event)
  "Put EVENT of a restore from the command loop on the usage log's record."
  (when (fboundp 'romacs-usage-log-event) (romacs-usage-log-event event)))

(defun warm-restart--restore-parts (form then)
  "Hand each part of FORM to its reader, one after another, and call THEN
with the problems once every reader is through: one a reader that is
undefined or signalled."
  (let ((parts (plist-get form :parts)) (problems nil))
    (cl-labels ((next ()
                  (if (null parts)
                      (funcall then (nreverse problems))
                    (pcase-let ((`(,reader . ,data) (pop parts)) (called nil) (start (float-time)))
                      (cl-flet ((through ()
                                  (unless called
                                    (setq called t)
                                    (warm-restart--timed (list :part reader) start)
                                    (next))))
                        (condition-case err
                            (funcall reader data #'through)
                          (error (push (list :part reader :reason (error-message-string err)) problems)
                                 (through))))))))
      (next))))

(defun warm-restart--restore-globals (form buffers &optional part)
  "Restore FORM's kill ring and registers, which point into BUFFERS; PART
`early' the kill ring alone, `registers' the registers alone.
What FORM does not carry stays as it is here."
  (unless (eq part 'registers)
    (when (plist-member form :kill-ring)
      (setq kill-ring (plist-get form :kill-ring)
            kill-ring-yank-pointer (nthcdr (or (plist-get form :yank-index) 0) kill-ring))))
  (unless (eq part 'early)
    (warm-restart--restore-registers form buffers)))

(defun warm-restart--restore-registers (form buffers)
  "Restore FORM's registers, positions in BUFFERS."
  (warm-restart--locally
    (pcase-dolist (`(,char . ,value) (plist-get form :registers))
      (set-register char (pcase value
                           (`(warm-restart-position ,id ,pos) (warm-restart--marker (gethash id buffers) pos))
                           (`(file-query ,file ,pos) (or (warm-restart--marker (find-buffer-visiting file) pos) value))
                           (_ value))))))

(defun warm-restart--load-userlock ()
  "Load userlock.el so its functions never autoload over a binding."
  (dolist (function '(ask-user-about-lock ask-user-about-supersession-threat
                      userlock--ask-user-about-supersession-threat))
    (when (autoloadp (symbol-function function))
      (autoload-do-load (symbol-function function) function))))

(defun warm-restart--lock (buffers)
  "Lock the files of the modified BUFFERS, as their next edit would.
Nothing asks here.  A lock another editor holds is left, named, and
asked about at the next edit of the buffer or of a view of its text
\(`warm-restart-lock-pending').
A file changed on disk since it was read is named: saving asks."
  (warm-restart--load-userlock)
  (let (problems)
    (cl-letf (((symbol-function 'ask-user-about-lock)
               (lambda (_file opponent)
                 (push (list :lock opponent :reason "file locked by another editor; asks at the next edit") problems)
                 (setq-local warm-restart-lock-pending t)
                 nil))
              ((symbol-function 'ask-user-about-supersession-threat)
               (lambda (file)
                 (push (list :lock file :reason "changed on disk since it was read; saving asks first") problems))))
      (dolist (buffer buffers)
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (when (and buffer-file-name (buffer-modified-p) (not (buffer-base-buffer)))
              (condition-case err (lock-buffer)
                (error (push (list :lock buffer-file-name :reason (error-message-string err)) problems))))))))
    (when problems
      (setq warm-restart-last-report (plist-put warm-restart-last-report :locks problems)))))

(defun warm-restart--activate ()
  "Run and clear `warm-restart-activate-functions'; return their problems.
A quit ends the one it reached alone: what that one had to take up may
not have arrived, so its problem keeps the image."
  (let ((functions warm-restart-activate-functions) problems)
    (setq warm-restart-activate-functions nil)
    (dolist (function functions)
      (condition-case err (funcall function)
        (error (push (list :activate function :reason (error-message-string err)) problems))
        (quit (push (list :activate function :text t :reason (error-message-string err)) problems))))
    (nreverse problems)))

(defun warm-restart--applied (form records buffers problems &optional laid-out)
  "The restore's state once FORM's RECORDS are back in BUFFERS with
PROBLEMS: its globals restored, and the text checked.  LAID-OUT: its
windows and all but its registers were already (`warm-restart--lay-out')."
  (let ((warm-restart-passive t)) (warm-restart--restore-globals form buffers (and laid-out 'registers)))
  (list :form form :records records :buffers buffers :laid-out laid-out
        :problems (append (warm-restart--verify records buffers) problems)))

(defun warm-restart--lay-out (form records buffers)
  "Show FORM's windows with the buffers of RECORDS restored so far in
BUFFERS, first in the buffer list, and its kill ring; its registers wait
for every buffer.  A terminal or a view shown takes up its work now, not
after the buffers no window shows.  The problems: an error or a quit here
is one, which keeps the image, and the other buffers still come back."
  (let ((warm-restart--problems nil))
    (setq warm-restart--histories nil warm-restart--history-names nil)
    (condition-case err
        (progn
          (let ((warm-restart-passive t)) (warm-restart--restore-globals form buffers 'early))
          (warm-restart--show-windows form records buffers)
          (setq warm-restart-windows-awaited nil)
          (setq warm-restart--problems (append (warm-restart--activate) warm-restart--problems)))
      ((error quit) (push (list :activate 'windows :text t :reason (error-message-string err)) warm-restart--problems)))
    (setq warm-restart-windows-awaited nil)
    warm-restart--problems))

;;;; Claiming the image

(defun warm-restart--own-image-p (file)
  "Non-nil when FILE is in one of Romacs's two image directories.  One kept
anywhere else, as a supervisor's rollback copy, is never renamed or deleted."
  (member (file-name-directory (expand-file-name file))
          (list (warm-restart--base-directory) (romacs-checkpoint--directory))))

(defun warm-restart--claim (image)
  "Claim IMAGE for this process, then remove the pending record naming it;
the file to restore.  In that order: until the claim is made the record
leads the next start to the image, and after it the claim is found once
this process is gone (`romacs-checkpoint-stale').  An IMAGE kept
elsewhere, or that cannot be claimed, stays where it is, its record too."
  (let ((source (romacs-checkpoint--image-source image)))
    (when (and (warm-restart--own-image-p source) (romacs-checkpoint--claim image))
      (with-demoted-errors "warm-restart: %S" (warm-restart--claim-pending source)))
    (or (romacs-checkpoint--image-file image) source)))

(defun warm-restart--copies (file)
  "The image and claims that are copies of image FILE, by name and digest:
what an attempt at the same restart that ended left."
  (let* ((name (romacs-checkpoint--original-name (file-name-nondirectory file)))
         (directory (romacs-checkpoint--directory))
         (digest (lambda (image) (ignore-errors (nth 3 (romacs-checkpoint--read-header image)))))
         (own (funcall digest file)))
    (seq-filter (lambda (copy) (and own (equal own (funcall digest copy))))
                (cons (expand-file-name name (warm-restart--base-directory))
                      (seq-filter (lambda (claim) (memq (romacs-checkpoint--file-status claim) '(self dead)))
                                  (and (file-directory-p directory)
                                       (directory-files directory t (format "\\`claiming-.*-%s\\'" (regexp-quote name)))))))))

(defun warm-restart--discard-image (file)
  "Delete image FILE, unless it is kept elsewhere (`warm-restart--own-image-p'),
its copies (`warm-restart--copies'), and a record left naming none."
  (let ((image (expand-file-name (romacs-checkpoint--original-name (file-name-nondirectory file))
                                 (warm-restart--base-directory))))
    (dolist (copy (append (warm-restart--copies file) (and (warm-restart--own-image-p file) (list file))))
      (ignore-error file-missing (delete-file copy)))
    (unless (file-exists-p image) (warm-restart--claim-pending image))))

(defun warm-restart--settle (image state)
  "Delete IMAGE, which STATE restored whole, once this session's own
checkpoint holds its unsaved text (`romacs-checkpoint--hold'); a problem
saying why it stays, else nil.  A view's own data (a chat's draft) is its
package's again: no checkpoint carries it."
  (condition-case err
      (let ((unsaved (cl-loop for record in (plist-get state :records)
                              for buffer = (gethash (plist-get record :id) (plist-get state :buffers))
                              when (and (not (eq (plist-get record :strategy) 'handler))
                                        (romacs-checkpoint--unsaved-record-p record)
                                        (buffer-live-p buffer)
                                        (with-current-buffer buffer (warm-restart-unsaved-p)))
                              collect buffer)))
        (unless (romacs-checkpoint--hold unsaved)
          (error "This session's checkpoint does not hold its unsaved text"))
        (warm-restart--discard-image (romacs-checkpoint--image-file image))
        nil)
    ;; Cut short once the image was gone, it had settled.
    ((error quit) (when-let* ((file (romacs-checkpoint--image-file image)))
                    (list :image file :text t :reason (error-message-string err))))))

;;;; Startup restore

(defun warm-restart--restore-later (file)
  "Restore image FILE from the command loop, a record a turn: a session's
socket and window come first, and no large buffer holds them back or
freezes the session.  The buffers its windows show come first, then its
windows are laid out, then the rest come back while no key waits, their
modes waiting for each to be shown (`warm-restart--defer').  Its progress
is the `restore' stage of `romacs-startup-progress': the shown buffers'
until the layout, which the launch screen waits for, then every buffer's."
  (let ((start (float-time)) (image (romacs-checkpoint--image file)))
    (setq warm-restart--steps nil warm-restart--step-end start)
    (condition-case err
        (pcase-let* ((`(,form . ,blobs) (warm-restart--locally (warm-restart--read (warm-restart--claim image))))
                     (records (warm-restart--prepare form))
                     (`(,shown . ,unseen) (warm-restart--split form records)))
          (romacs-startup-progress 'restore "Restoring windows"
                                   (list :status 'running :done 0 :of (length shown) :seconds 0))
          ;; Every part first: a reader that changes a mode's code does
          ;; so before a restored buffer takes the mode.
          (warm-restart--restore-parts
           form (lambda (problems)
                  (condition-case err
                      (warm-restart--step image start form blobs records shown unseen 0 (make-hash-table :test #'equal)
                                          problems)
                    ((error quit) (warm-restart--report-later image start (list :error (error-message-string err))))))))
      ((error quit) (warm-restart--report-later image start (list :error (error-message-string err)))))))

(defun warm-restart--step (image start form blobs records pending unseen done buffers problems)
  "Restore the first of PENDING, the records of FORM's RECORDS shown in
its windows after the DONE restored, then the rest from the next turns of
the command loop; with none left, lay out its windows and go on with the
UNSEEN (`warm-restart--step-unseen') for the restore of IMAGE begun at
START."
  (condition-case err
      (if (null pending)
          (let ((problems (nconc (warm-restart--lay-out form records buffers) problems)))
            (warm-restart--log-event "laid-out")
            (warm-restart--step-unseen image start form blobs records unseen done buffers problems))
        (warm-restart--restored-one start blobs (+ done (length pending)) (car pending) done buffers problems nil
                                    (lambda (done problems)
                                      (run-at-time 0 nil #'warm-restart--step image start form blobs records
                                                   (cdr pending) unseen done buffers problems))))
    ((error quit) (warm-restart--stopped image start records done err))))

(defun warm-restart--step-unseen (image start form blobs records pending done buffers problems)
  "As `warm-restart--step', for PENDING, records no window shows: each once
no key waits (else when the editor is next idle), its modes waiting for
it to be shown; with none left, finish the restore."
  (condition-case err
      (cond ((null pending)
             (prog1 (warm-restart--report-later image start (warm-restart--applied form records buffers problems t))
               (warm-restart--wake-soon)))
            ((input-pending-p)
             (run-with-idle-timer 0.1 nil #'warm-restart--step-unseen image start form blobs records pending done buffers problems))
            (t (warm-restart--restored-one start blobs (length records) (car pending) done buffers problems t
                                           (lambda (done problems)
                                             (run-at-time 0 nil #'warm-restart--step-unseen image start form blobs records
                                                          (cdr pending) done buffers problems)))))
    ((error quit) (warm-restart--stopped image start records done err))))

(defun warm-restart--restored-one (start blobs of record done buffers problems defer next)
  "Restore RECORD with BLOBS into BUFFERS, DEFER its modes when non-nil,
say how far the restore begun at START is, after DONE of OF, and call
NEXT with the count done and the problems.  The launch screen may still
stand when one no window shows is back: its words stay."
  (warm-restart--locally
    (let* ((begun (float-time))
           (problems (nconc (let ((warm-restart--defer defer)) (warm-restart--restore-one record blobs buffers)) problems)))
      (warm-restart--timed (list :name (plist-get record :name) :mode (plist-get record :mode)) begun)
      (romacs-startup-progress 'restore (unless defer (format "Restoring windows %d/%d" (1+ done) of))
                               (list :status 'running :done (1+ done) :of of
                                     :name (plist-get record :name) :seconds (- (float-time) start)))
      (funcall next (1+ done) problems))))

(defun warm-restart--stopped (image start records done err)
  "End the restore of IMAGE begun at START, stopped by ERR after DONE of RECORDS."
  (warm-restart--report-later image start (list :error (format "stopped after %d of %d buffers: %s" done (length records)
                                                             (error-message-string err))
                                                :buffers done)))

(defun warm-restart--report-later (image start state)
  "Finish the restore of IMAGE begun at START with STATE, as the
`restore' step's end."
  (unwind-protect
      (let ((report (warm-restart--report image start state)))
        (romacs-startup-progress 'restore (if (plist-get report :error) "Session restore failed" "Session restored")
                                 (list :status (if (plist-get report :error) 'failed 'done)
                                       :done (warm-restart--accounted report) :of (plist-get report :records)
                                       :error (plist-get report :error) :warned t :seconds (plist-get report :seconds)))
        (warm-restart--log-event (if (plist-get report :error) "restore-failed" "restored"))
        report)
    (setq warm-restart--operation nil warm-restart-windows-awaited nil)))

;;;; Activation and reporting

(defun warm-restart--finish (state)
  "Lay out STATE's windows, order its buffers and activate them; return
the report."
  (let* ((form (plist-get state :form))
         (records (plist-get state :records))
         (buffers (plist-get state :buffers))
         (skipped 0)
         (warm-restart--problems nil))
    (if (plist-get state :laid-out)
        ;; Laid out before every buffer was back: their windows' histories
        ;; now, and at any layout put again.
        (progn (setq warm-restart--history-names (warm-restart--names records buffers))
               (warm-restart--restore-histories warm-restart--history-names))
      (setq warm-restart--history-names nil)
      (warm-restart--show-windows form records buffers))
    (setq warm-restart--histories nil)
    (setq warm-restart--problems (append (warm-restart--activate) warm-restart--problems))
    ;; The adopters have claimed what they restore.  What the previous
    ;; session left in the keeper and nobody claimed ends here, as it
    ;; would have ended with that session; what is marked kept stays, and
    ;; all of it when a quit kept an adopter from its claim.
    (when (and (fboundp 'romacs-keeper-attached-p) (romacs-keeper-attached-p)
               (cl-notany (lambda (problem) (and (plist-get problem :activate) (plist-get problem :text)))
                          (append warm-restart--problems (plist-get state :problems))))
      (ignore-errors (romacs-keeper-close-orphans)))
    (let ((modified (cl-loop for buffer being the hash-values of buffers
                             if (null buffer) do (cl-incf skipped)
                             else if (buffer-modified-p buffer) collect buffer)))
      (run-at-time 0 nil #'warm-restart--lock modified))
    (list :buffers (- (hash-table-count buffers) skipped) :skipped skipped
          :records (length records) :lost (plist-get form :lost)
          :companions (cl-loop for record in records
                               for buffer = (gethash (plist-get record :id) buffers)
                               when (and (plist-get record :companion) (buffer-live-p buffer))
                               collect (append (list :buffer (plist-get record :companion) :carried-in (buffer-name buffer))
                                               (and (plist-get record :transcript-of) '(:transcript t))))
          :problems (append (plist-get state :problems) (nreverse warm-restart--problems)))))

(defun warm-restart--accounted (report)
  "How many of REPORT's records were restored or explicitly declined."
  (+ (or (plist-get report :buffers) 0) (or (plist-get report :skipped) 0)))

(defun warm-restart--keep-p (report)
  "Non-nil when REPORT says carried text may not have arrived."
  (or (plist-get report :error)
      (cl-some (lambda (p) (plist-get p :text)) (plist-get report :problems))
      (< (warm-restart--accounted report) (plist-get report :records))))

(defun warm-restart--unrestored (report)
  "Lines naming the user's text REPORT's image did not carry, or \"\"."
  (let ((named (lambda (key words)
                 (when-let* ((names (cl-loop for entry in (plist-get report :lost)
                                             when (plist-get entry key) collect (format "%s" (plist-get entry :buffer)))))
                   (format "\n%s: %s" words (string-join names ", "))))))
    (concat (funcall named :unsaved "Unsaved text not restored")
            (funcall named :failed "Not restored, could not be saved"))))

(defun warm-restart--moved (report)
  "Lines saying where the text REPORT's restore moved is, and which
registers did not come back, or \"\".  A shell's transcript is one at
every restart: only the report lists it."
  (concat (cl-loop for c in (plist-get report :companions)
                   unless (plist-get c :transcript)
                   concat (format "\nThe text of %s carried in %s" (plist-get c :buffer) (plist-get c :carried-in)))
          (when-let* ((registers (cl-loop for entry in (plist-get report :lost)
                                          when (plist-get entry :register)
                                          collect (format "%s" (plist-get entry :register)))))
            (format "\nRegisters not carried: %s" (string-join registers ", ")))))

(defun warm-restart--announce (report)
  "Say what REPORT's restore did.  A failure, or text of the user's that is
not back, is a warning, which stays; the rest is a message.  What is left
out by design, at every restart, only the report lists."
  (let* ((lost (warm-restart--unrestored report)) (moved (warm-restart--moved report))
         (count (length (plist-get report :problems)))
         (problems (and (> count 0) (format (ngettext "%d problem" "%d problems" count) count)))
         (report-key (substitute-command-keys "\\[warm-restart-report]"))
         (error (plist-get report :error)) (buffers (or (plist-get report :buffers) 0))
         (failed (and (warm-restart--keep-p report)
                      (format "Session %s: %s.\n%s%s%s%s"
                              (if (and error (= buffers 0)) "not restored" "restored in part")
                              (string-remove-suffix "." (or error problems "not every buffer is back"))
                              (if (file-exists-p (plist-get report :file)) "Your saved session is kept: " "See ")
                              report-key lost moved))))
    (when-let* ((text (or failed (and (not (string-empty-p lost)) (concat (substring lost 1) "\nSee " report-key)))))
      (display-warning 'warm-restart text))
    (unless failed
      (message "Session restored: %d %s%s%s" buffers (ngettext "buffer" "buffers" buffers) moved
               (cond (problems (concat "\n" problems ": " report-key))
                     ((string-empty-p moved) "")
                     (t (concat "\nSee " report-key)))))))

(defun warm-restart-typed-dropped (n)
  "Say, once the user pauses, that N keys typed during the restart did
nothing: the restart's own messages come first.  The host calls this
\(romacs-vm-gui prompt/discard.rs)."
  (run-with-idle-timer 1 nil #'message "Ignored %d key%s typed during the restart" n (if (= n 1) "" "s")))

(defun warm-restart--report (image start state)
  "Finish STATE's restore of IMAGE begun at START; return the report."
  (warm-restart--locally
    (let ((report (append (list :file (or (romacs-checkpoint--image-file image) (romacs-checkpoint--image-source image)))
                          (if (plist-get state :error) state
                            (condition-case err (warm-restart--finish state)
                              ((error quit) (list :error (error-message-string err) :buffers (length (plist-get state :records)))))))))
      (setq report (append (list :seconds (- (float-time) start) :steps (reverse warm-restart--steps)) report))
      (setq warm-restart--steps nil warm-restart--step-end nil)
      (unless (warm-restart--keep-p report)
        (when-let* ((problem (warm-restart--settle image state)))
          (setq report (plist-put report :problems (cons problem (plist-get report :problems))))))
      (setq warm-restart-last-report report)
      ;; No buffer is being restored now: a size that came meanwhile counts,
      ;; before a warning takes a window.
      (with-demoted-errors "warm-restart: %S" (warm-restart--put-again))
      (warm-restart--announce report)
      report)))

(provide 'warm-restart-restore)
;;; warm-restart-restore.el ends here
