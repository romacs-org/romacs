;;; romacs-agent-log-threads.el --- The threads of a chat's round  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Which threads a chat shows under its transcript, and in what order.  A
;; round (romacs-agent-round.el) is the threads that have not ended, and
;; those that ended since the user last wrote.  The first are rows: those
;; that need the user, then the others, each as they started, so that work
;; alone moves no row.  The others are counted.
;;
;; `romacs-agent-log-threads-of' reads worker rows once.  From then on
;; `romacs-agent-log-threads-change' takes one row at a time, and the threads
;; that ended cost it nothing, however many there are.  Their lines make
;; one card, each line a card of its own that joins the one above it: the
;; view (romacs-agent-log-activity.el) writes only those that changed.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-core)
(require 'romacs-agent-status)
(require 'romacs-agent-selection)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-ui-marks)
(require 'romacs-ui-card)

(defconst romacs-agent-log-threads-cap 8
  "How many threads have a row.  Those that need the user all have one.")

(defconst romacs-agent-log-threads-states
  '((working chip-working "Working") (approval chip-you "Needs approval") (question chip-you "Asks you")
    (watching watching "Job") (waiting waiting "Workers") (queued message "Queued") (limited limited "Limit")
    (idle task-idle "Idle") (completed completed nil) (failed failure "Failed"))
  "The glyph roles and labels for delegated threads.")

;;; One thread's row

(defun romacs-agent-log-threads-id (row)
  "The id of the delegated session worker ROW is, or nil for a harness's
own subagent: a row as the session's record has it, or as its summary does."
  (or (plist-get row :id) (and-let* ((child (plist-get row :session))) (romacs-agent-id child))))

(defun romacs-agent-log-threads-key (row)
  "The state thread ROW shows: what goes on in it, settled or not, else how
it was left."
  (or (plist-get row :going)
      (if (eq (plist-get row :key) 'settled) (plist-get row :inactive) (plist-get row :key))))

(defun romacs-agent-log-threads-asks-p (row)
  "Whether thread ROW needs the user."
  (memq (romacs-agent-log-threads-key row) '(approval question)))

(defun romacs-agent-log-threads-open-p (row)
  "Whether thread ROW has not ended: something goes on in it, or it waits
for its usage limit to reset."
  (and (romacs-agent-log-threads-id row)
       (let ((key (romacs-agent-log-threads-key row))) (or (memq key romacs-agent-ui--live-keys) (eq key 'limited)))))

(defun romacs-agent-log-threads-ended-p (row since)
  "Whether thread ROW ended in the round that began SINCE, nil for none known."
  (and since (romacs-agent-log-threads-id row) (not (romacs-agent-log-threads-open-p row))
       (>= (or (plist-get row :ended) 0) since)))

(defun romacs-agent-log-threads-failed-p (row)
  "Whether thread ROW, ended, failed."
  (eq (plist-get row :inactive) 'failed))

(defun romacs-agent-log-threads-before-p (a b)
  "Whether thread A's row comes before B's: nothing it does moves it, but
that it needs the user.  One with no time of its start comes last."
  (let ((asks (romacs-agent-log-threads-asks-p a)))
    (if (not (eq (null asks) (null (romacs-agent-log-threads-asks-p b)))) asks
      (let ((x (or (plist-get a :started) most-positive-fixnum)) (y (or (plist-get b :started) most-positive-fixnum)))
        (or (< x y) (and (= x y) (string< (romacs-agent-log-threads-id a) (romacs-agent-log-threads-id b))))))))

(defun romacs-agent-log-threads--limit (resets now)
  "The label of a thread at its usage limit until RESETS, if known.
Within a day of NOW that is the hour, else the day."
  (if (not (and (numberp resets) (> resets now))) "Limit"
    (format-time-string (if (< (- resets now) 86400) "Limit until %H:%M" "Limit until %b %-d") resets)))

(defun romacs-agent-log-threads-label (row)
  "Return the short activity label for delegated thread ROW."
  (let ((unit (plist-get row :unit)) (key (romacs-agent-log-threads-key row)))
    (cond (unit (romacs-agent-watch-label unit))
          ((eq key 'limited) (romacs-agent-log-threads--limit (plist-get row :resets) (float-time)))
          (t (nth 2 (assq key romacs-agent-log-threads-states))))))

(defun romacs-agent-log-threads-model (row)
  "What delegated thread ROW runs on, without its harness's name, or nil."
  (when-let* ((harness (plist-get row :harness))
              (model (plist-get row :model))
              ((stringp model))
              ((not (string-empty-p model))))
    (romacs-agent-ui--instance nil harness model nil)))

;;; The card's lines

(defconst romacs-agent-log-threads--columns '((90 18 18) (64 15 14))
  "The columns of a line's state and model on a card at least so wide, as
\(WIDTH STATE MODEL).  The first leaves the state room for a time.")

(defun romacs-agent-log-threads-clip (text width)
  "A single line of TEXT that fits WIDTH."
  (let ((line (if (string-match-p "  \\|[^ -~]" text)
                  (replace-regexp-in-string "[[:space:]]+" " " text)
                text)))
    ;; The caller can add a face to the result, even when it fits.
    (if (<= (string-width line) width) (copy-sequence line)
      (truncate-string-to-width line width nil nil (truncate-string-ellipsis)))))

(defun romacs-agent-log-threads--card (&rest parts)
  "One line of the threads' card, of `romacs-ui-card's PARTS."
  (apply #'romacs-ui-card nil :id 'romacs-agent-log-threads parts))

(defun romacs-agent-log-threads--state (row columns)
  "What thread ROW does, in COLUMNS."
  (let ((label (pcase (romacs-agent-log-threads-key row)
                 ('watching "Waits for a job")
                 ('limited (let ((until (romacs-agent-log-threads-label row))) (if (<= (length until) columns) until "Limit")))
                 (_ (romacs-agent-log-threads-label row)))))
    (propertize label 'face (if (romacs-agent-log-threads-asks-p row) 'romacs-agent-approval 'romacs-ui-card-note))))

(defun romacs-agent-log-threads--mark (row)
  "The mark of thread ROW, not at work."
  (if (romacs-agent-log-threads-asks-p row) (propertize (romacs-agent-glyph 'chip-you) 'face 'romacs-agent-approval)
    (propertize (romacs-agent-glyph 'chip-rests) 'face 'romacs-ui-card-note)))

(defun romacs-agent-log-threads-line (row mark width)
  "Thread ROW's line on a card WIDTH columns wide, after MARK, two columns,
if it is at work.  Its state and model stand at stops from the card's right
edge.  Short of room, the model goes first, and the title is cut last."
  (pcase-let* ((`(,state ,model) (cdr (or (seq-find (lambda (stops) (>= width (car stops))) romacs-agent-log-threads--columns)
                                          '(0 15 nil))))
               ;; A card's lines stand in two columns from either edge.
               (state-at (+ 2 state (if model (+ 2 model) 0))))
    (cl-flet ((stop (at) (propertize " " 'display `(space :align-to (- right ,at)))))
      (romacs-agent-log-threads--card
       :head (concat (or mark (romacs-agent-log-threads--mark row))
                     (propertize " " 'display '(space :align-to 5))
                     (romacs-agent-log-threads-clip (or (plist-get row :title) "Delegated thread")
                                                    (max 8 (- width state-at 5 2)))
                     (stop state-at) (romacs-agent-log-threads--state row state)
                     (when-let* ((name (and model (romacs-agent-log-threads-model row))))
                       (concat (stop (+ 2 model))
                               (propertize (romacs-agent-log-threads-clip name model) 'face 'romacs-ui-card-note))))))))

;;; The round

(cl-defstruct (romacs-agent-log-threads (:constructor romacs-agent-log-threads--make) (:copier nil))
  "The threads of a round: when it began (SINCE), the rows of those not
ended, in order (OPEN), and how many ENDED, of them how many FAILED."
  since open (ended 0) (failed 0))

(defun romacs-agent-log-threads--tally (threads row delta)
  "Add DELTA to what THREADS counts of ROW, if it ended in their round."
  (when (romacs-agent-log-threads-ended-p row (romacs-agent-log-threads-since threads))
    (cl-incf (romacs-agent-log-threads-ended threads) delta)
    (when (romacs-agent-log-threads-failed-p row) (cl-incf (romacs-agent-log-threads-failed threads) delta))))

(defun romacs-agent-log-threads-ordered (rows)
  "The threads of worker ROWS that have not ended, in their order."
  (sort (seq-filter #'romacs-agent-log-threads-open-p rows) #'romacs-agent-log-threads-before-p))

(defun romacs-agent-log-threads-of (rows since)
  "The round that began SINCE, of worker ROWS."
  (let ((threads (romacs-agent-log-threads--make :since since :open (romacs-agent-log-threads-ordered rows))))
    (dolist (row rows threads) (romacs-agent-log-threads--tally threads row 1))))

(defun romacs-agent-log-threads--insert (row rows)
  "ROWS, in order, with ROW in its place."
  (let ((at (or (cl-position-if (lambda (other) (romacs-agent-log-threads-before-p row other)) rows) (length rows))))
    (append (take at rows) (cons row (nthcdr at rows)))))

(defun romacs-agent-log-threads--stays-p (old row)
  "Whether ROW, not ended, keeps the place it had as OLD."
  (and old row (romacs-agent-log-threads-open-p old) (romacs-agent-log-threads-open-p row)
       (eq (null (romacs-agent-log-threads-asks-p old)) (null (romacs-agent-log-threads-asks-p row)))
       (equal (plist-get old :started) (plist-get row :started))))

(defun romacs-agent-log-threads--in-p (threads row)
  "Whether ROW, if any, is one of THREADS."
  (and row (or (romacs-agent-log-threads-open-p row)
               (romacs-agent-log-threads-ended-p row (romacs-agent-log-threads-since threads)))))

(defun romacs-agent-log-threads-change (threads old row)
  "Have THREADS say ROW, nil for a thread gone, where they said OLD, nil for
a new one.  Non-nil when that changed more than ROW's own line."
  (let ((open (romacs-agent-log-threads-open threads)))
    (cond ((romacs-agent-log-threads--stays-p old row)
           (setf (romacs-agent-log-threads-open threads) (cl-substitute row old open :test #'eq :count 1))
           nil)
          ((or (romacs-agent-log-threads--in-p threads old) (romacs-agent-log-threads--in-p threads row))
           (when old
             (setq open (remq old open))
             (romacs-agent-log-threads--tally threads old -1))
           (when row
             (when (romacs-agent-log-threads-open-p row) (setq open (romacs-agent-log-threads--insert row open)))
             (romacs-agent-log-threads--tally threads row 1))
           (setf (romacs-agent-log-threads-open threads) open)
           t))))

(defun romacs-agent-log-threads-total (threads)
  "How many threads THREADS' round has."
  (+ (length (romacs-agent-log-threads-open threads)) (romacs-agent-log-threads-ended threads)))

(defun romacs-agent-log-threads-asking (threads)
  "How many of THREADS need the user: they come first."
  (let ((open (romacs-agent-log-threads-open threads)))
    (or (cl-position-if-not #'romacs-agent-log-threads-asks-p open) (length open))))

(defun romacs-agent-log-threads-shown (threads)
  "The rows THREADS show."
  (take (max romacs-agent-log-threads-cap (romacs-agent-log-threads-asking threads))
        (romacs-agent-log-threads-open threads)))

;;; What the card says of all of them

(defun romacs-agent-log-threads-head (threads)
  "The first line of THREADS' card: how many, and who waits or how they ended."
  (let ((total (romacs-agent-log-threads-total threads)) (asking (romacs-agent-log-threads-asking threads))
        (failed (romacs-agent-log-threads-failed threads)))
    (romacs-agent-log-threads--card
     :head (romacs-ui-card-head (if (= total 1) "1 thread" (format "%d threads" total))
                                :meta (cond ((> asking 0) (format "%d waiting on you" asking))
                                            ((romacs-agent-log-threads-open threads) nil)
                                            ((> failed 0) (format "%d failed" failed))
                                            (t "all done"))))))

(defun romacs-agent-log-threads-more (threads)
  "The last line of THREADS' card, for those under way or ended without a
row, or nil.  All ended, the first line says so."
  (let* ((shown (length (romacs-agent-log-threads-shown threads))) (more (- (romacs-agent-log-threads-total threads) shown))
         (failed (romacs-agent-log-threads-failed threads)))
    (when (and (> shown 0) (> more 0))
      (romacs-agent-log-threads--card
       :footer (concat (format "%d more" more) (and (> failed 0) (format ", %d failed" failed)))))))

(provide 'romacs-agent-log-threads)
;;; romacs-agent-log-threads.el ends here
