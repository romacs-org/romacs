;;; romacs-agent-board-store.el --- The board's last store read  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The local board paints from the loaded sessions and its last read of
;; the store's unloaded rows, then reads the store once it has painted:
;; opening it, filtering it, scrolling on or a loaded session's event
;; waits on no disk.  A read asks for the rows of the view shown alone
;; (`romacs-agent-index-window').  A read that waits lets other work run;
;; one outdated meanwhile, or of a view no longer shown, is dropped.

;;; Code:
(require 'cl-lib)
(require 'romacs-agent-fold)
(require 'romacs-agent-index)
(require 'romacs-agent-summary)
(require 'romacs-agent-history-read)
(require 'romacs-agent-source)

(declare-function romacs-list-windows "romacs-list" (buffer))

;;; The view: what the user chose, kept in the board's buffer

(defcustom romacs-agent-board-window-limit 64
  "Unloaded root sessions the board reads at first for the view shown.
Set nil to read every session on disk before it paints."
  :type '(choice (const :tag "Read all" nil) integer)
  :group 'romacs-agent)

(defvar romacs-agent-board-source romacs-agent-log-local
  "Whose sessions the board shows and opens: this editor's or a remote's.")

(defvar-local romacs-agent-board--settled nil "Non-nil: the Settled view shows.")
(defvar-local romacs-agent-board--words nil "Filter terms every thread shown matches, or nil.")
(defvar-local romacs-agent-board--window-size nil "Current unloaded root window size, growing as the user scrolls.")

(defvar-local romacs-agent-board--listing nil
  "The board's prepared listing as (SOURCE VIEW TARGET . DATA), of VIEW
\(`romacs-agent-board--asked') alone, or with TARGET nil of every session.")

(defun romacs-agent-board--full-needed-p (source)
  "Whether the board reads every session of SOURCE before it paints:
another machine's, or this one's when the user asked for no window."
  (or (null romacs-agent-board-window-limit)
      (not (romacs-agent-log-local-source-p source))))

;;; The last read

(cl-defstruct (romacs-agent-board--read (:constructor romacs-agent-board--read-make))
  "A store read: SOURCE's unloaded ROWS for VIEW (`romacs-agent-board--asked'),
LIMIT roots of them asked for, 0 when none was read yet, MORE left out.
CLAIMED are the rows that go on with a listed transcript, HISTORY those
transcripts, both for Settled alone."
  source view (limit 0) (more 0) claimed history rows)

(defvar-local romacs-agent-board--unloaded nil
  "The last store read (`romacs-agent-board--read'), or nil.")

(defvar-local romacs-agent-board--other-view nil
  "The last unfiltered read of the view not shown, active or Settled, or
nil: drawn at once when that view shows again, until it is read anew.")

(defvar-local romacs-agent-board--store-epoch 0
  "Bumped as each store read is kept: a read that began earlier is dropped.")

(defvar-local romacs-agent-board--store-timer nil
  "The pending read of the store after the board paints, `reading' while
it runs, `again' when another was asked for meanwhile, `again-later'
when that one can wait.")

(defvar-local romacs-agent-board--store-stale nil
  "Non-nil when the store may have changed since the last read: the board
reads it after its next paint while shown.  `later': by another session's
event alone, which can wait (`romacs-agent-board--store-every').")

(defvar-local romacs-agent-board--store-reading nil
  "What the read under way asks for, as (SOURCE VIEW TARGET), or nil.")

(defvar-local romacs-agent-board--store-read-at 0 "When the last store read ended.")

(defvar-local romacs-agent-board--history-stale t
  "Non-nil when the transcripts are to be listed again with the next read.")

(defvar-local romacs-agent-board--store-changed-function nil
  "Draws this board when a store read changed it, called with whether that
was the first read of the view shown; nil outside a board.")

(defconst romacs-agent-board--store-every 2
  "Seconds at least between store reads only other sessions' events ask for.")

(defvar romacs-agent-board--after-paint 'interactive
  "Whether the local board paints from its last store read and reads the
store after it paints.  `interactive' means unless `noninteractive';
nil reads the store before every paint whose listing changed.")

(defun romacs-agent-board--after-paint-p ()
  "Whether the board reads the store after it paints."
  (if (eq romacs-agent-board--after-paint 'interactive)
      (not noninteractive)
    romacs-agent-board--after-paint))

(defun romacs-agent-board--asked ()
  "What the view shown asks of the store, as (SETTLED . WORDS)."
  (cons (and romacs-agent-board--settled t) romacs-agent-board--words))

(defun romacs-agent-board--target ()
  "How many unloaded roots the view shown asks for."
  (or romacs-agent-board--window-size romacs-agent-board-window-limit))

(defun romacs-agent-board--list-history ()
  "List the transcripts, once for whatever asked meanwhile; a listing
quit is asked for again."
  (let ((board (current-buffer)) (listed nil))
    (setq romacs-agent-board--history-stale nil)
    (unwind-protect (progn (romacs-agent-history-list) (setq listed t))
      (when (and (not listed) (buffer-live-p board))
        (with-current-buffer board (setq romacs-agent-board--history-stale t))))))

(defun romacs-agent-board--store-rows (source view target)
  "Read SOURCE's first TARGET unloaded roots of VIEW from the store now."
  (when (and (car view) romacs-agent-board--history-stale)
    (romacs-agent-board--list-history))
  (let ((found (romacs-agent-index-window target (car view) (cdr view)
                                          (and (car view) (romacs-agent-history-names)))))
    (romacs-agent-board--read-make
     :source source :view view :limit target :more (plist-get found :more)
     :claimed (plist-get found :claimed) :history (and (car view) romacs-agent-history--listing)
     :rows (plist-get found :rows))))

(defun romacs-agent-board--keep-unloaded (unloaded)
  "Keep UNLOADED as the last store read, outdating any read under way."
  (cl-incf romacs-agent-board--store-epoch)
  (when-let* ((old romacs-agent-board--unloaded)
              ((null (cdr (romacs-agent-board--read-view old))))
              ((not (equal (romacs-agent-board--read-view old) (romacs-agent-board--read-view unloaded)))))
    (setq romacs-agent-board--other-view old))
  (setq romacs-agent-board--unloaded unloaded))

(defun romacs-agent-board--read-shown (source)
  "The last read of SOURCE's view shown, or nil when none is held."
  (let ((view (romacs-agent-board--asked)))
    (cl-find-if (lambda (read)
                  (and read (eq (romacs-agent-board--read-source read) source)
                       (equal (romacs-agent-board--read-view read) view)))
                (list romacs-agent-board--unloaded romacs-agent-board--other-view))))

(defun romacs-agent-board--without-row (read id)
  "READ, or nil, without unloaded session ID's row."
  (if (not (and read (assoc id (romacs-agent-board--read-rows read)))) read
    (let ((read (copy-romacs-agent-board--read read)))
      (setf (romacs-agent-board--read-rows read)
            (cl-remove id (romacs-agent-board--read-rows read) :key #'car :test #'equal))
      read)))

(defun romacs-agent-board--forget-other-view (id)
  "Hold the read of the view shown alone, without session ID's row: its
settlement moved it between the views, and both reads have it where it was."
  (setq romacs-agent-board--unloaded
        (romacs-agent-board--without-row (or (romacs-agent-board--read-shown romacs-agent-board-source)
                                             romacs-agent-board--unloaded)
                                         id)
        romacs-agent-board--other-view nil))

(defun romacs-agent-board--store-wanted (&optional outdated)
  "Read the store after the board's next paint while shown.  OUTDATED: a
read under way may have missed the change, and is read again."
  (when outdated (cl-incf romacs-agent-board--store-epoch))
  (setq romacs-agent-board--store-stale t))

(defun romacs-agent-board--store-stop ()
  "Cancel the board's pending store read: its buffer goes or changes mode."
  (when (timerp romacs-agent-board--store-timer) (cancel-timer romacs-agent-board--store-timer))
  (setq romacs-agent-board--store-timer nil))

(defun romacs-agent-board--covers-p (read source view target)
  "Whether READ holds SOURCE's first TARGET unloaded roots of VIEW."
  (and read
       (eq (romacs-agent-board--read-source read) source)
       (equal (romacs-agent-board--read-view read) view)
       (let ((limit (romacs-agent-board--read-limit read)))
         (or (<= target limit) (and (> limit 0) (zerop (romacs-agent-board--read-more read)))))))

(defun romacs-agent-board--window-read (source target)
  "The store read the view shown draws SOURCE's first TARGET unloaded
roots from.  After paint, the last one while it covers them.  When it
does not, the view's own earlier read, or what the last one holds of it,
is drawn meanwhile, and the store read next."
  (let ((kept romacs-agent-board--unloaded) (view (romacs-agent-board--asked)))
    (cond ((not (romacs-agent-board--after-paint-p))
           (setq romacs-agent-board--store-stale nil)
           (romacs-agent-board--keep-unloaded (romacs-agent-board--store-rows source view target)))
          ((romacs-agent-board--covers-p kept source view target) kept)
          (t (unless (equal romacs-agent-board--store-reading (list source view target))
               (romacs-agent-board--store-wanted))
             (cond ((romacs-agent-board--read-shown source))
                   ((and kept (eq (romacs-agent-board--read-source kept) source)) kept)
                   (t (romacs-agent-board--read-make :source source :view view)))))))

(defun romacs-agent-board--reading-p ()
  "Whether the view shown has no store read of its own yet."
  (and (romacs-agent-board--after-paint-p)
       (not (romacs-agent-board--full-needed-p romacs-agent-board-source))
       (not (romacs-agent-board--read-shown romacs-agent-board-source))))

(defun romacs-agent-board--store-read (read)
  "Keep READ (`romacs-agent-board--store-rows'); non-nil when it changed."
  (let ((old romacs-agent-board--unloaded))
    (romacs-agent-board--keep-unloaded read)
    (not (equal old read))))

(defun romacs-agent-board--reread-row (id)
  "Read unloaded session ID's row afresh into the last store read: one
session's files, never the history, after a user acted on it unloaded.
The window is read again after paint, refilling what settling emptied."
  (romacs-agent-board--forget-other-view id)
  (when-let* ((kept romacs-agent-board--unloaded) ((> (romacs-agent-board--read-limit kept) 0)))
    (let ((row (romacs-agent-index-one id))
          (rest (romacs-agent-board--read-rows kept))
          (read (copy-romacs-agent-board--read kept)))
      (when (and row (null (romacs-agent-store-row-parent row)))
        (setq rest (romacs-agent-index--sort-desc (cons row rest))))
      (setf (romacs-agent-board--read-rows read) rest)
      (romacs-agent-board--keep-unloaded read)))
  (romacs-agent-board--store-wanted t))

;;; Reading after paint

(defun romacs-agent-board--refresh-soon (buffer &optional later)
  "Read BUFFER's store window once the board has painted: one read pending.
LATER: only what other sessions did asks for it, so it waits until
`romacs-agent-board--store-every' seconds passed since the last."
  (with-current-buffer buffer
    (when (and (romacs-agent-board--after-paint-p)
               (not (romacs-agent-board--full-needed-p romacs-agent-board-source)))
      (let ((wait (if later (- (+ romacs-agent-board--store-read-at romacs-agent-board--store-every) (float-time)) 0)))
        (pcase romacs-agent-board--store-timer
          ;; Asked while a read runs: read once more after it.
          ((or 'reading 'again-later) (setq romacs-agent-board--store-timer (if later 'again-later 'again)))
          ('again)
          ((and timer (guard (not (and timer later))))
           (when timer (cancel-timer timer))
           (setq romacs-agent-board--store-timer
                 (if (> wait 0) (run-with-timer wait nil #'romacs-agent-board--store-refresh buffer)
                   (run-with-idle-timer 0 nil #'romacs-agent-board--store-refresh buffer)))))))))

(defun romacs-agent-board--store-refresh (buffer)
  "Know new sessions, read BUFFER's store window and draw what it changed.
The read may wait: no other starts meanwhile, and one another read, view
or source outdated is dropped.  One asked for meanwhile, or dropped as
outdated, reads again after it, so new sessions are still found."
  (when (romacs-agent-board--store-buffer-p buffer)
    ;; This read answers what was asked so far; what is asked meanwhile
    ;; asks again.
    (with-current-buffer buffer
      (setq romacs-agent-board--store-timer 'reading
            romacs-agent-board--store-stale nil))
    (let ((outcome nil))
      (unwind-protect (setq outcome (romacs-agent-board--store-read-now buffer))
        (when (romacs-agent-board--store-buffer-p buffer)
          (with-current-buffer buffer
            (let ((again romacs-agent-board--store-timer))
              (setq romacs-agent-board--store-timer nil
                    romacs-agent-board--store-reading nil
                    romacs-agent-board--store-read-at (float-time))
              ;; Quit, or its view gone: nothing it was asked is answered.
              (unless outcome (romacs-agent-board--store-wanted))
              (cond ((or (eq outcome 'outdated) (eq again 'again)) (romacs-agent-board--refresh-soon buffer))
                    ((eq again 'again-later) (romacs-agent-board--refresh-soon buffer t))))))))))

(defun romacs-agent-board--store-buffer-p (buffer)
  "Whether BUFFER is live and a board still, whose store read may go on."
  (and (buffer-live-p buffer)
       (buffer-local-value 'romacs-agent-board--store-changed-function buffer)))

(defun romacs-agent-board--store-read-now (buffer)
  "Know new sessions, then read BUFFER's store window and keep it if current.
Return `kept', `outdated' when a newer read was kept meanwhile or another
view is shown, or nil when there was no window to read."
  (romacs-agent-know-sessions)
  (when (romacs-agent-board--store-buffer-p buffer)
    (with-current-buffer buffer
      (let ((source romacs-agent-board-source) (view (romacs-agent-board--asked))
            (epoch romacs-agent-board--store-epoch) (target (romacs-agent-board--target)))
        (when (and (not (romacs-agent-board--full-needed-p source)) (integerp target))
          (setq romacs-agent-board--store-reading (list source view target))
          (let ((read (romacs-agent-board--store-rows source view target)))
            (when (and (romacs-agent-board--store-buffer-p buffer)
                       (eq source (buffer-local-value 'romacs-agent-board-source buffer)))
              (with-current-buffer buffer
                (cond ((not (and (eql epoch romacs-agent-board--store-epoch) (equal view (romacs-agent-board--asked))))
                       'outdated)
                      (t (let ((first (romacs-agent-board--reading-p)))
                           (when (romacs-agent-board--store-read read)
                             (romacs-agent-board--store-changed source first)))
                         'kept))))))))))

(defun romacs-agent-board--store-changed (source first)
  "Make the listing again from SOURCE's new store read; draw it if shown.
FIRST: the view shown had none before."
  (setq romacs-agent-board--listing nil)
  (when (and (romacs-list-windows (current-buffer)) (not (romacs-agent-board--full-needed-p source)))
    (funcall romacs-agent-board--store-changed-function first)))

(provide 'romacs-agent-board-store)
;;; romacs-agent-board-store.el ends here
